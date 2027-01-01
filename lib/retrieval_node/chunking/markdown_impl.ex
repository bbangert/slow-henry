defmodule RetrievalNode.Chunking.MarkdownImpl do
  @moduledoc """
  Pure-Elixir chunker for text that isn't code: markdown prose (repo docs,
  Drive docs) and verbatim text (config files, plain text, Jira issues).

  **Markdown** (`"markdown"`) is read as blocks — runs of lines separated by
  blank lines, ATX headings (`#` … `######`), and fenced code blocks
  (```` ``` ```` / `~~~`, never split on a blank line, and whose `#` lines are
  not headings). Blocks are packed into chunks of about the target size
  (`HeuristicImpl.max_chunk_bytes/0`):

    * a heading starts a new chunk once the current one has `@min_bytes`;
      smaller sections merge into one chunk;
    * headings stay with their section: where a chunk is cut, the headings the
      next block sits under go with that block, so a chunk ends on a heading
      only when that section is empty;
    * the breadcrumb is the heading trail the chunk's blocks share
      (`"Incident log > Timeline"`), without emphasis markers or backslash
      escapes, each title cut at `@max_title_chars`;
    * a block larger than the target is split on line boundaries, at a blank
      line when there is one;
    * a last chunk under `@min_bytes` merges into the previous one.

  **Verbatim** languages (`verbatim_languages/0`) are read as one fenced
  block: `#` is a comment there, so no heading is detected, and lines are
  packed up to the target, splitting at blank lines when possible. Their
  breadcrumb is empty.

  A line is never cut, so one longer than the target makes a chunk that is
  too (as in `HeuristicImpl`). Same pre-flight guards as `TreeSitterImpl`
  (size cap, binary content), so `Ingest.FileIngest` skips the same inputs
  whichever chunker runs. There is no NIF and no parse timeout: the work is
  linear in the size of the source.
  """

  @behaviour RetrievalNode.Chunking

  alias RetrievalNode.Chunking
  alias RetrievalNode.Chunking.HeuristicImpl

  @max_bytes Application.compile_env(:retrieval_node, [:chunking, :max_bytes], 2_000_000)

  # Same soft target as HeuristicImpl, so chunk sizes stay comparable.
  @target_bytes HeuristicImpl.max_chunk_bytes()
  # Below this, a chunk is a fragment: it absorbs the next section, or merges
  # into the previous chunk when it is the last one.
  @min_bytes 400
  # A heading goes into the breadcrumb of every chunk under it, which is stored
  # and embedded: a runaway `#` line must not be repeated throughout the file.
  @max_title_chars 120

  @verbatim_languages ~w(yaml json toml ini properties terraform dockerfile ignore text)

  @heading ~r/\A {0,3}(\#{1,6})(?=[ \t]|\z)/
  # A backtick fence's info string can't contain a backtick: that line is
  # inline code, and reading it as a fence would swallow the rest of the file.
  # A fence may follow a list marker (`- ```sh`); missing that opener would read
  # its closer as one, to the same effect.
  @fence ~r/\A( {0,3}(?:(?:[-+*]|\d{1,9}[.)])[ \t]{1,4})?)(?:(`{3,})[^`]*|(~{3,}).*)\z/
  # Emphasis around a run of text (`**Notes**`, `_Draft_`), not inside a word,
  # so `process_payment` keeps its underscore.
  @emphasis ~r/(?<![\w*])(\*{1,3}|_{1,3})(?=\S)(.+?)(?<=\S)\1(?![\w*])/u
  # CommonMark backslash escapes, as Google Docs exports them (`2024.11.12 \-`).
  @escape ~r/\\([!-\/:-@\[-`{-~])/

  @impl true
  def allowed_languages, do: ["markdown" | @verbatim_languages]

  @doc "The languages chunked line by line, without heading detection."
  @spec verbatim_languages() :: [String.t()]
  def verbatim_languages, do: @verbatim_languages

  @impl true
  def chunk(source, language) when is_binary(source) do
    cond do
      byte_size(source) > @max_bytes -> {:error, :too_large}
      Chunking.binary_content?(source) -> {:error, :binary_content}
      language == "markdown" -> {:ok, chunk_markdown(lines(source))}
      language in @verbatim_languages -> {:ok, chunk_verbatim(lines(source))}
      true -> {:error, :unsupported_language}
    end
  end

  # {line, 1-based line number}, without a byte-order mark (it would hide a
  # heading on the first line) and with CRLF/CR normalized like HeuristicImpl.
  defp lines(source) do
    source
    |> String.replace_prefix("﻿", "")
    |> String.replace(~r/\r\n?/, "\n")
    |> String.split("\n")
    |> Enum.with_index(1)
  end

  # --- verbatim --------------------------------------------------------------

  defp chunk_verbatim(lines) do
    lines
    |> split_lines()
    |> Enum.map(&build(&1, "", "config_block"))
  end

  # --- markdown: blocks ------------------------------------------------------

  defp chunk_markdown(lines) do
    lines
    |> blocks()
    |> with_trails()
    |> pack()
    |> merge_tail()
    |> Enum.map(&build_section/1)
  end

  # Blocks in document order: %{type: :heading | :text | :fence, lines, level,
  # title}. `lines` is accumulated reversed and put back in order on close.
  defp blocks(lines) do
    {blocks, current, _fence} = Enum.reduce(lines, {[], nil, nil}, &block_step/2)
    blocks |> close(current) |> Enum.reverse()
  end

  # Inside a fence: every line belongs to it, until the closing one.
  defp block_step({line, _n} = entry, {blocks, current, fence}) when fence != nil do
    current = add_line(current, entry)

    if closes_fence?(line, fence),
      do: {close(blocks, current), nil, nil},
      else: {blocks, current, fence}
  end

  defp block_step({line, _n} = entry, {blocks, current, nil}) do
    cond do
      blank?(line) ->
        {close(blocks, current), nil, nil}

      opener = fence_opener(line) ->
        {close(blocks, current), new_block(:fence, entry), opener}

      heading = heading(line) ->
        {level, title} = heading
        block = %{new_block(:heading, entry) | level: level, title: title}
        {close(close(blocks, current), block), nil, nil}

      current == nil ->
        {blocks, new_block(:text, entry), nil}

      true ->
        {blocks, add_line(current, entry), nil}
    end
  end

  defp new_block(type, entry), do: %{type: type, lines: [entry], level: nil, title: nil}

  defp add_line(block, entry), do: %{block | lines: [entry | block.lines]}

  defp close(blocks, nil), do: blocks

  defp close(blocks, block) do
    lines = Enum.reverse(block.lines)
    [Map.merge(block, %{lines: lines, bytes: bytes(lines)}) | blocks]
  end

  # `## Title ##` is "Title"; `#hashtag` and a bare `##` are not headings.
  defp heading(line) do
    with [marker, hashes] <- Regex.run(@heading, line),
         rest = binary_part(line, byte_size(marker), byte_size(line) - byte_size(marker)),
         title when title != "" <- rest |> String.trim() |> drop_closing_hashes() do
      {byte_size(hashes), clean_title(title)}
    else
      _ -> nil
    end
  end

  # A closing run of `#` counts only after a space: `# C#` keeps its `#`.
  defp drop_closing_hashes(title) do
    stripped = String.trim_trailing(title, "#")

    cond do
      stripped == "" -> ""
      String.ends_with?(stripped, [" ", "\t"]) -> String.trim_trailing(stripped)
      true -> title
    end
  end

  # The title goes into the breadcrumb, which is embedded: drop markup that
  # isn't words. The chunk text keeps the heading as written.
  defp clean_title(title) do
    title
    |> String.slice(0, @max_title_chars)
    |> String.replace(@emphasis, "\\2")
    |> String.replace(@escape, "\\1")
  end

  # {the run of backticks or tildes, the column it starts at}, or nil.
  defp fence_opener(line) do
    case Regex.run(@fence, line) do
      [_, prefix | runs] -> {Enum.find(runs, &(&1 != "")), columns(prefix)}
      nil -> nil
    end
  end

  # Closed by a run of the same character, at least as long, alone on its line
  # and indented at most three columns past the opener's: deeper than that it
  # is the fence's content.
  defp closes_fence?(line, {run, column}) do
    [indent] = Regex.run(~r/\A[ \t]*/, line)
    closer = line |> String.replace_prefix(indent, "") |> String.trim_trailing()

    columns(indent) <= column + 3 and
      String.starts_with?(closer, run) and
      String.trim_leading(closer, String.first(run)) == ""
  end

  # The column an ASCII line prefix ends at, with tab stops every four.
  defp columns(prefix) do
    for <<char <- prefix>>, reduce: 0 do
      column -> if char == ?\t, do: column + 4 - rem(column, 4), else: column + 1
    end
  end

  # Each block gets the heading trail it sits under (a heading, its own).
  defp with_trails(blocks) do
    {blocks, _stack} =
      Enum.map_reduce(blocks, [], fn block, stack ->
        stack = enter(stack, block)
        {Map.put(block, :trail, Enum.map(stack, &elem(&1, 1))), stack}
      end)

    blocks
  end

  # A heading closes the sections at its level or deeper, then opens its own.
  defp enter(stack, %{type: :heading, level: level, title: title}),
    do: Enum.reject(stack, fn {open, _} -> open >= level end) ++ [{level, title}]

  defp enter(stack, _block), do: stack

  # --- markdown: packing -----------------------------------------------------

  # A chunk is %{blocks (newest first), bytes, content?}; `content?` is false
  # while it only holds headings.
  defp pack(blocks) do
    {done, current} = Enum.reduce(blocks, {[], nil}, &pack_step/2)
    done |> push(current) |> Enum.reverse()
  end

  defp pack_step(%{type: :heading} = block, {done, current}) do
    if cut_at_heading?(current) do
      {done, ancestors} = cut(done, current, block.level)
      {done, new_chunk([block | ancestors])}
    else
      {done, add(current, block)}
    end
  end

  defp pack_step(block, {done, current}) do
    if fits?(current, block) do
      {done, add(current, block)}
    else
      # Text sits under any heading, so below the deepest level.
      {done, ancestors} = cut(done, current, 7)
      start(done, ancestors, block)
    end
  end

  defp cut_at_heading?(nil), do: false

  defp cut_at_heading?(%{content?: content?, bytes: bytes}),
    do: bytes >= @target_bytes or (content? and bytes >= @min_bytes)

  defp fits?(nil, block), do: block.bytes <= @target_bytes
  defp fits?(chunk, block), do: chunk.bytes + block.bytes <= @target_bytes

  # Ends the current chunk before a block at `level`, keeping back the headings
  # it ends on that the block sits under (newest first).
  defp cut(done, nil, _level), do: {done, []}

  defp cut(done, chunk, level) do
    {ancestors, body} = split_ancestors(chunk.blocks, level)
    {push(done, new_chunk(body)), ancestors}
  end

  defp split_ancestors([%{type: :heading, level: open} = heading | older], level)
       when open < level do
    {ancestors, body} = split_ancestors(older, open)
    {[heading | ancestors], body}
  end

  defp split_ancestors(blocks, _level), do: {[], blocks}

  # Opens a chunk with `block` under `headings`. An oversized block is split:
  # its first piece joins the headings, the middle ones are chunks of their
  # own, and the last stays open so the small blocks after it can join.
  defp start(done, headings, %{bytes: bytes} = block) when bytes <= @target_bytes,
    do: {done, new_chunk([block | headings])}

  defp start(done, headings, block) do
    [first | rest] =
      block.lines
      |> split_lines()
      |> Enum.map(&%{block | lines: &1, bytes: bytes(&1)})

    Enum.reduce(rest, {done, new_chunk([first | headings])}, fn piece, {done, current} ->
      {push(done, current), new_chunk([piece])}
    end)
  end

  defp add(nil, block), do: new_chunk([block])

  defp add(chunk, block) do
    %{
      blocks: [block | chunk.blocks],
      bytes: chunk.bytes + block.bytes,
      content?: chunk.content? or block.type != :heading
    }
  end

  defp new_chunk([]), do: nil

  defp new_chunk(blocks) do
    %{
      blocks: blocks,
      bytes: Enum.sum_by(blocks, & &1.bytes),
      content?: Enum.any?(blocks, &(&1.type != :heading))
    }
  end

  defp push(chunks, nil), do: chunks
  defp push(chunks, chunk), do: [chunk | chunks]

  # A small last chunk merges into the previous one; headings with nothing
  # after them always join the content before them.
  defp merge_tail(chunks) do
    case Enum.reverse(chunks) do
      [last, prev | rest] ->
        small? =
          last.bytes < @min_bytes and prev.bytes + last.bytes <= @target_bytes + @min_bytes

        if small? or (prev.content? and not last.content?),
          do: Enum.reverse([new_chunk(last.blocks ++ prev.blocks) | rest]),
          else: chunks

      _ ->
        chunks
    end
  end

  defp build_section(chunk) do
    blocks = Enum.reverse(chunk.blocks)
    trail = blocks |> Enum.map(& &1.trail) |> Enum.reduce(&common_prefix/2)

    blocks
    |> Enum.flat_map(& &1.lines)
    |> build(Enum.join(trail, " > "), "markdown_section")
  end

  defp common_prefix([x | a], [x | b]), do: [x | common_prefix(a, b)]
  defp common_prefix(_a, _b), do: []

  # --- line splitting --------------------------------------------------------

  # Pieces of about @target_bytes, without leading or trailing blank lines. A
  # piece ends at its last blank line once past half the target, else at the
  # line that reaches the target — so a line longer than the target is a piece
  # of its own.
  defp split_lines(lines) do
    case Enum.drop_while(lines, fn {line, _} -> blank?(line) end) do
      [] ->
        []

      lines ->
        {piece, rest} = take_piece(lines, [], 0, 0, nil)
        [drop_trailing_blanks(piece) | split_lines(rest)]
    end
  end

  # `acc` is reversed and `count` its length; `cut` is how many lines to keep
  # when stopping at the last blank line seen past half the target.
  defp take_piece([], acc, _count, _bytes, _cut), do: {Enum.reverse(acc), []}

  defp take_piece([{line, _} = entry | rest], acc, count, bytes, cut) do
    bytes = bytes + byte_size(line) + 1
    acc = [entry | acc]
    count = count + 1
    cut = if blank?(line) and bytes >= div(@target_bytes, 2), do: count, else: cut

    cond do
      bytes < @target_bytes ->
        take_piece(rest, acc, count, bytes, cut)

      cut != nil ->
        {piece, back} = acc |> Enum.reverse() |> Enum.split(cut)
        {piece, back ++ rest}

      true ->
        {Enum.reverse(acc), rest}
    end
  end

  defp drop_trailing_blanks(lines) do
    lines
    |> Enum.reverse()
    |> Enum.drop_while(fn {line, _} -> blank?(line) end)
    |> Enum.reverse()
  end

  # --- output ----------------------------------------------------------------

  defp build(lines, breadcrumb, kind) do
    {_, start_line} = List.first(lines)
    {_, end_line} = List.last(lines)

    %{
      text: text(lines),
      breadcrumb: breadcrumb,
      start_line: start_line,
      end_line: end_line,
      kind: kind,
      parse_status: :ok
    }
  end

  # The blank lines between a chunk's blocks aren't in `lines`: put one back
  # wherever the line numbers jump.
  defp text(lines) do
    {parts, _prev} =
      Enum.reduce(lines, {[], nil}, fn {line, n}, {acc, prev} ->
        acc = if prev != nil and n > prev + 1, do: ["" | acc], else: acc
        {[line | acc], n}
      end)

    parts |> Enum.reverse() |> Enum.join("\n")
  end

  defp bytes(lines), do: Enum.sum_by(lines, fn {line, _} -> byte_size(line) + 1 end)

  defp blank?(line), do: String.trim(line) == ""
end
