defmodule RetrievalNode.Ingest.Jira.Adf do
  @moduledoc """
  Renders an Atlassian Document Format tree (a Jira Cloud description) as
  markdown, keeping its headings, lists, code blocks and tables.

  Covers the nodes Jira produces: headings, paragraphs, bullet, ordered and
  task lists (nested), code blocks (with their language), blockquotes,
  panels, expands, rules, tables, and the inline nodes — text, links,
  mentions, emojis, dates, statuses, inline cards. Media is dropped (its
  caption isn't); an unknown node renders its children, so its text is never
  lost.

  Text marks are not rendered: a delimiter inside or against a secret hides it
  from `Ingest.Scrubber`, so text that reads as one run stays one run. Link
  targets are listed at the end instead. The block markup that is rendered is
  what the scrubber reads through between a key and its value.

  `:heading_offset` pushes every heading down that many levels (capped at
  6), for a description that sits under the issue's own `#` heading.
  """

  @doc "Markdown for an ADF document (or a plain string, passed through)."
  @spec to_markdown(map() | String.t() | nil, keyword()) :: String.t()
  def to_markdown(doc, opts \\ [])
  def to_markdown(nil, _opts), do: ""
  def to_markdown(text, _opts) when is_binary(text), do: String.trim(text)

  def to_markdown(%{} = doc, opts) do
    offset = Keyword.get(opts, :heading_offset, 0)
    body = doc |> children() |> blocks(offset) |> String.trim()

    case doc |> links() |> Enum.uniq() |> Enum.reject(&String.contains?(body, &1)) do
      [] -> body
      links -> String.trim("#{body}\n\nLinks:\n" <> Enum.map_join(links, "\n", &"- #{&1}"))
    end
  end

  defp links(node) do
    own = for %{"type" => "link", "attrs" => %{"href" => href}} <- node["marks"] || [], do: href
    Enum.filter(own, &is_binary/1) ++ Enum.flat_map(children(node), &links/1)
  end

  # --- blocks ----------------------------------------------------------------

  defp blocks(nodes, offset) do
    nodes
    |> Enum.map(&block(&1, offset))
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp block(%{"type" => "paragraph"} = node, _offset), do: inline(children(node))

  defp block(%{"type" => "heading"} = node, offset) do
    level = min((attr(node, "level") || 1) + offset, 6)
    text = node |> children() |> inline() |> String.replace("\n", " ") |> String.trim()
    if text == "", do: "", else: String.duplicate("#", level) <> " " <> text
  end

  defp block(%{"type" => "bulletList"} = node, offset),
    do: list(node, offset, fn _i -> "- " end)

  defp block(%{"type" => "orderedList"} = node, offset) do
    first = attr(node, "order") || 1
    list(node, offset, fn i -> "#{first + i}. " end)
  end

  # A nested task list is a sibling of the items it belongs under.
  defp block(%{"type" => "taskList"} = node, offset) do
    node
    |> children()
    |> Enum.map_join("\n", fn
      %{"type" => "taskItem"} = item ->
        box(item) <> inline(children(item))

      # Holds blocks where a `taskItem` holds inline nodes.
      %{"type" => "blockTaskItem"} = item ->
        indent(blocks(children(item), offset), "  ", box(item))

      %{"type" => "taskList"} = nested ->
        indent(block(nested, offset), "  ", "  ")

      other ->
        block(other, offset)
    end)
  end

  defp block(%{"type" => "decisionList"} = node, _offset) do
    Enum.map_join(children(node), "\n", &("- " <> inline(children(&1))))
  end

  defp block(%{"type" => "codeBlock"} = node, _offset) do
    code = node |> children() |> Enum.map_join(&(&1["text"] || ""))
    fence = fence(code)
    "#{fence}#{attr(node, "language")}\n#{code}\n#{fence}"
  end

  defp block(%{"type" => type} = node, offset) when type in ["blockquote", "panel"],
    do: quote_lines(blocks(children(node), offset))

  defp block(%{"type" => type} = node, offset) when type in ["expand", "nestedExpand"] do
    title = attr(node, "title")
    body = blocks(children(node), offset)
    if title in [nil, ""], do: body, else: "#{title}\n\n#{body}"
  end

  defp block(%{"type" => "rule"}, _offset), do: "---"

  defp block(%{"type" => "table"} = node, _offset), do: table(children(node))

  defp block(%{"type" => type} = node, _offset) when type in ["blockCard", "embedCard"],
    do: attr(node, "url") || ""

  defp block(%{"type" => "media"}, _offset), do: ""

  # Unknown block: keep its text. A node with inline children renders as a
  # paragraph, one with block children as blocks.
  defp block(%{"content" => content} = node, offset) when is_list(content) do
    if Enum.all?(content, &inline_node?/1),
      do: inline(content),
      else: blocks(children(node), offset)
  end

  defp block(node, _offset), do: inline([node])

  defp box(item), do: if(attr(item, "state") == "DONE", do: "- [x] ", else: "- [ ] ")

  # A list item's first block follows the marker; its other blocks and nested
  # lists are indented under it.
  defp list(node, offset, marker) do
    node
    |> children()
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {item, i} ->
      prefix = marker.(i)

      item
      |> children()
      |> Enum.map(&block(&1, offset))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")
      |> indent(String.duplicate(" ", String.length(prefix)), prefix)
    end)
  end

  # `first` goes before the first line, `padding` before every other non-blank one.
  defp indent(text, padding, first) do
    [head | tail] = String.split(text, "\n")
    Enum.join([first <> head | Enum.map(tail, &if(&1 == "", do: "", else: padding <> &1))], "\n")
  end

  defp quote_lines(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ">"
      line -> "> " <> line
    end)
  end

  # Rows of `| a | b |`; a header separator after the first row when it is
  # made of header cells. Cell text is flattened to one line.
  defp table(rows) do
    lines =
      Enum.map(rows, fn row ->
        cells = Enum.map(children(row), &cell_text/1)
        {"| " <> Enum.join(cells, " | ") <> " |", length(cells), header_row?(row)}
      end)

    case lines do
      [{first, width, true} | rest] ->
        separator = "|" <> String.duplicate(" --- |", width)
        Enum.join([first, separator | Enum.map(rest, &elem(&1, 0))], "\n")

      _ ->
        Enum.map_join(lines, "\n", &elem(&1, 0))
    end
  end

  defp header_row?(row) do
    cells = children(row)
    cells != [] and Enum.all?(cells, &(&1["type"] == "tableHeader"))
  end

  defp cell_text(cell) do
    cell
    |> unfence()
    |> children()
    |> blocks(0)
    |> String.replace(~r/\s*\n\s*/, " ")
    |> String.replace("|", "\\|")
    |> String.trim()
  end

  # A fence can't open and close on the single line a cell gets.
  defp unfence(%{"type" => "codeBlock"} = node), do: %{node | "type" => "paragraph"}

  defp unfence(%{"content" => content} = node) when is_list(content),
    do: %{node | "content" => Enum.map(content, &unfence/1)}

  defp unfence(node), do: node

  # --- inline ----------------------------------------------------------------

  defp inline(nodes), do: Enum.map_join(nodes, &inline_node/1)

  defp inline_node(%{"type" => "text", "text" => text}), do: text

  defp inline_node(%{"type" => "hardBreak"}), do: "\n"
  defp inline_node(%{"type" => "mention"} = node), do: attr(node, "text") || ""

  defp inline_node(%{"type" => "emoji"} = node),
    do: attr(node, "text") || attr(node, "shortName") || ""

  defp inline_node(%{"type" => "inlineCard"} = node), do: attr(node, "url") || ""
  defp inline_node(%{"type" => "status"} = node), do: "[#{attr(node, "text")}]"
  defp inline_node(%{"type" => "date"} = node), do: date(attr(node, "timestamp"))
  defp inline_node(%{"content" => content}) when is_list(content), do: inline(content)
  defp inline_node(_node), do: ""

  defp inline_node?(%{"type" => type})
       when type in ~w(text hardBreak mention emoji inlineCard status date placeholder),
       do: true

  defp inline_node?(_node), do: false

  # A fence longer than any run of backticks in `code`, so the code can't close it.
  defp fence(code) do
    longest =
      ~r/`+/
      |> Regex.scan(code)
      |> Enum.map(fn [run] -> byte_size(run) end)
      |> Enum.max(fn -> 0 end)

    String.duplicate("`", max(3, longest + 1))
  end

  # ADF dates are epoch milliseconds, as a string.
  defp date(ms) do
    with ms when is_binary(ms) <- ms,
         {ms, ""} <- Integer.parse(ms),
         {:ok, datetime} <- DateTime.from_unix(ms, :millisecond) do
      datetime |> DateTime.to_date() |> Date.to_iso8601()
    else
      _ -> ""
    end
  end

  defp children(node), do: List.wrap(node["content"])
  defp attr(node, key), do: get_in(node, ["attrs", key])
end
