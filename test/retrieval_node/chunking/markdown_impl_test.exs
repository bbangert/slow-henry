defmodule RetrievalNode.Chunking.MarkdownImplTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Chunking.MarkdownImpl

  defp chunk(source, lang \\ "markdown") do
    {:ok, chunks} = MarkdownImpl.chunk(source, lang)
    chunks
  end

  defp paragraph(words), do: Enum.map_join(1..words, " ", &"word#{&1}")

  describe "markdown" do
    test "a short document is one chunk, headings and all" do
      source = "# Title\n\nIntro.\n\n## Part\n\nBody.\n"

      assert [chunk] = chunk(source)
      assert chunk.text == "# Title\n\nIntro.\n\n## Part\n\nBody."
      assert {chunk.start_line, chunk.end_line} == {1, 7}
      assert chunk.kind == "markdown_section"
      assert chunk.parse_status == :ok
    end

    test "a heading starts a new chunk once the current one is big enough" do
      source = "# Doc\n\n#{paragraph(80)}\n\n## Next\n\n#{paragraph(80)}\n"

      assert [first, second] = chunk(source)
      assert first.text =~ ~r/\A# Doc\n\nword1 /
      assert second.text =~ ~r/\A## Next\n\nword1 /
      assert first.breadcrumb == "Doc"
      assert second.breadcrumb == "Doc > Next"
    end

    test "a heading is never the last line of a chunk" do
      source = "## A\n\n#{paragraph(80)}\n\n## B\n\n#{paragraph(200)}\n"

      chunks = chunk(source)
      assert length(chunks) >= 2

      for chunk <- chunks do
        refute chunk.text |> String.split("\n") |> List.last() |> String.starts_with?("#")
      end
    end

    test "small sections merge, and the breadcrumb is the trail they share" do
      source = "# Doc\n\n## A\n\nshort a\n\n## B\n\nshort b\n"

      assert [chunk] = chunk(source)
      assert chunk.breadcrumb == "Doc"
    end

    test "blocks pack up to the target size" do
      source = Enum.map_join(1..30, "\n\n", fn _ -> paragraph(20) end)
      chunks = chunk(source)

      assert length(chunks) in 3..5
      assert Enum.all?(chunks, &(byte_size(&1.text) <= 1_500 + 400))
    end

    test "a small last chunk merges into the previous one" do
      source = "#{paragraph(200)}\n\n## Additional\n\n- [ ] done\n"

      assert List.last(chunk(source)).text =~ "## Additional\n\n- [ ] done"
      refute Enum.any?(chunk(source), &String.starts_with?(&1.text, "## Additional"))
    end

    test "a # line inside a fence is not a heading, and a fence is not split on blank lines" do
      source = "# Doc\n\n```sh\n# install\n\nmix deps.get\n```\n\nAfter.\n"

      assert [chunk] = chunk(source)
      assert chunk.breadcrumb == "Doc"
      assert chunk.text =~ "```sh\n# install\n\nmix deps.get\n```"
    end

    test "a ~~~ fence closes only on a ~~~ line at least as long" do
      source = "~~~~\n```\n~~~\n# not a heading\n~~~~\n\n# Real\n\ntext\n"

      assert [chunk] = chunk(source)
      assert chunk.breadcrumb == ""
      assert chunk.text =~ "# not a heading"
    end

    test "an oversized block is split on line boundaries, at blank lines when it can" do
      # Two-line paragraphs: a cut at any line would part some pair.
      code =
        Enum.map_join(1..40, "\n\n", fn i ->
          "open_#{i}(#{paragraph(4)})\nclose_#{i}(#{paragraph(4)})"
        end)

      source = "# Doc\n\n```\n#{code}\n```\n"
      chunks = chunk(source)

      assert length(chunks) >= 2
      assert hd(chunks).text =~ ~r/\A# Doc\n\n```\nopen_1/

      for chunk <- Enum.drop(chunks, -1) do
        assert chunk.text |> String.split("\n") |> List.last() =~ ~r/\Aclose_/
      end

      assert Enum.all?(chunks, &(byte_size(&1.text) <= 1_500 + 400))
      refute Enum.any?(chunks, &(&1.text =~ ~r/\A\s|\s\z/))
    end

    test "a single line longer than the target is a chunk of its own" do
      long = String.duplicate("x", 3_000)

      assert [chunk] = chunk(long)
      assert chunk.text == long
    end

    test "the heading trail follows levels" do
      source = """
      # A

      #{paragraph(80)}

      ## B

      #{paragraph(80)}

      ### C

      #{paragraph(80)}

      ## D

      #{paragraph(80)}
      """

      assert Enum.map(chunk(source), & &1.breadcrumb) == ["A", "A > B", "A > B > C", "A > D"]
    end

    test "headings lose emphasis and backslash escapes in the breadcrumb, not in the text" do
      assert [%{breadcrumb: "📝 Notes", text: text}] = chunk("# **📝 Notes**\n\ntext\n")
      assert text =~ "# **📝 Notes**"
      assert [%{breadcrumb: "Details"}] = chunk("## __Details__\n\ntext\n")

      assert [%{breadcrumb: "2024.11.12 - Supervisor"}] =
               chunk("# 2024.11.12 \\- Supervisor\n\nx\n")

      assert [%{breadcrumb: "Draft plan"}] = chunk("# _Draft_ plan\n\nx\n")
      assert [%{breadcrumb: "process_payment flow"}] = chunk("# process_payment flow\n\nx\n")
      assert [%{breadcrumb: "a * b * c"}] = chunk("# a * b * c\n\nx\n")
    end

    test "closing #s, #hashtags and empty headings" do
      assert [%{breadcrumb: "Title"}] = chunk("## Title ##\n\ntext\n")
      assert [%{breadcrumb: ""}] = chunk("#hashtag\n\ntext\n")
      assert [%{breadcrumb: ""}] = chunk("#\n\ntext\n")
      assert [%{breadcrumb: "C#"}] = chunk("# C#\n\ntext\n")
    end

    test "a merged PR with a title, a description and sections is one or two chunks" do
      source = """
      # CLOUD-1 Route every sign-up through the new handler

      Pull request #12 in acme/app by @dev, merged 2026-08-10
      https://github.com/acme/app/pull/12

      #{paragraph(60)}

      ## Proposed change

      #{paragraph(15)}

      #{Enum.map_join(1..5, "\n", fn i -> "- `apps/file_#{i}.ts` — #{paragraph(25)}" end)}

      ## Additional

      - [ ] Secrets has been updated or is not applicable.
      - [ ] The deployment configuration has been updated or is not applicable.

      ## Reviews

      **@lead (APPROVED):** LGTM
      """

      chunks = chunk(source)
      assert length(chunks) in 1..2
      assert Enum.all?(chunks, &String.starts_with?(&1.breadcrumb, "CLOUD-1 Route"))
      assert Enum.join(Enum.map(chunks, & &1.text)) =~ "LGTM"
    end

    test "empty and blank documents have no chunks" do
      assert chunk("") == []
      assert chunk("\n\n  \n") == []
    end

    test "CRLF is normalized" do
      assert [chunk] = chunk("# T\r\n\r\na\r\nb\r\n")
      assert chunk.text == "# T\n\na\nb"
    end
  end

  describe "verbatim languages" do
    test "# is a comment, not a heading" do
      source = "# Settings\nkey: value\n\n# More\nother: 1\n"

      assert [chunk] = chunk(source, "yaml")
      assert chunk.breadcrumb == ""
      assert chunk.kind == "config_block"
      assert chunk.text == String.trim_trailing(source)
    end

    test "a large file is packed into pieces of about the target size" do
      source = Enum.map_join(1..400, "\n", &~s(  "key_#{&1}": "value number #{&1}",))
      chunks = chunk("{\n#{source}\n}\n", "json")

      assert length(chunks) > 5
      assert Enum.all?(chunks, &(byte_size(&1.text) <= 1_500 + 100))
      assert hd(chunks).start_line == 1
      assert List.last(chunks).text =~ ~r/}\z/
    end

    test "every verbatim language is accepted" do
      for lang <- MarkdownImpl.verbatim_languages() do
        assert {:ok, [_]} = MarkdownImpl.chunk("a = 1\n", lang)
      end
    end
  end

  describe "headings stay with their section" do
    defp level(line) do
      case Regex.run(~r/\A(\#{1,6}) /, line) do
        [_, hashes] -> byte_size(hashes)
        nil -> nil
      end
    end

    # The rule: a chunk ends on a heading only if that section is empty, i.e.
    # the next chunk opens with a heading at its level or above.
    defp orphaned_headings(chunks) do
      lines = fn chunk -> chunk.text |> String.split("\n") |> Enum.reject(&(&1 == "")) end

      for [chunk, next] <- Enum.chunk_every(chunks, 2, 1, :discard),
          open = level(List.last(lines.(chunk))),
          below = level(hd(lines.(next))),
          open != nil and (below == nil or below > open),
          do: List.last(lines.(chunk))
    end

    test "when the block after a merged heading doesn't fit" do
      source = "#{paragraph(15)}\n\n## Section\n\n#{paragraph(230)}\n"

      assert [intro, section] = chunk(source)
      refute intro.text =~ "## Section"
      assert section.text =~ ~r/\A## Section\n\nword1 /
      assert section.breadcrumb == "Section"
    end

    test "when several nested headings precede that block" do
      source = "#{paragraph(15)}\n\n## A\n\n### B\n\n#{paragraph(230)}\n"

      assert [_intro, section] = chunk(source)
      assert section.text =~ ~r/\A## A\n\n### B\n\nword1 /
      assert section.breadcrumb == "A"
    end

    test "when a subsection heading is where the chunk is cut" do
      # The parent heading takes the chunk past the minimum size, so the cut
      # comes at the child.
      source =
        "#{paragraph(50)}\n\n## Parent #{paragraph(12)}\n\n### Child\n\n#{paragraph(80)}\n"

      assert [intro, section] = chunk(source)
      refute intro.text =~ "## Parent"
      assert section.text =~ ~r/\A## Parent [^\n]+\n\n### Child\n\nword1 /
    end

    test "an empty section stays behind, and out of the next breadcrumb" do
      source = "# Doc\n\n#{paragraph(15)}\n\n## Empty\n\n## Real\n\n#{paragraph(230)}\n"

      assert [first, second] = chunk(source)
      assert String.ends_with?(first.text, "## Empty")
      assert second.text =~ ~r/\A## Real\n/
      assert second.breadcrumb == "Doc > Real"
    end

    test "in random documents of headings and paragraphs" do
      for seed <- 1..300 do
        :rand.seed(:exsss, {seed, seed * 7, seed * 13})

        source =
          Enum.map_join(1..Enum.random(1..60), "\n\n", fn _ ->
            Enum.random([
              "# #{paragraph(2)}",
              "## #{paragraph(Enum.random(1..40))}",
              "### #{paragraph(2)}",
              paragraph(Enum.random(1..60)),
              paragraph(Enum.random(180..400))
            ])
          end)

        assert orphaned_headings(chunk(source)) == [], "seed #{seed}"
      end
    end

    test "a run of headings longer than a chunk is still cut" do
      source = Enum.map_join(1..400, "\n", &"## Heading number #{&1}")

      chunks = chunk(source)
      assert length(chunks) > 3
      assert Enum.all?(chunks, &(byte_size(&1.text) <= 3_500))
    end

    test "a heading with nothing after it joins the last chunk, however big" do
      long = String.duplicate("x", 3_000)

      assert [only] = chunk("#{long}\n\n## Empty\n")
      assert String.ends_with?(only.text, "## Empty")
    end
  end

  # Random documents from every kind of line the block parser distinguishes.
  defp random_document(seed) do
    :rand.seed(:exsss, {seed, seed * 7, seed * 13})

    Enum.map_join(1..Enum.random(1..80), "\n", fn _ ->
      Enum.random([
        "",
        "",
        "# #{paragraph(Enum.random(1..5))}",
        "### #{paragraph(Enum.random(1..5))}",
        "##",
        "```",
        "~~~~",
        "```not a fence```",
        "  - item #{paragraph(Enum.random(1..20))}",
        paragraph(Enum.random(1..60)),
        paragraph(Enum.random(200..400)),
        "é — ünïcode #{paragraph(3)}"
      ])
    end)
  end

  test "every non-blank line is in exactly one chunk, in order, in any language" do
    for seed <- 1..300, lang <- ["markdown", "yaml"] do
      source = random_document(seed)
      lines = String.split(source, "\n")
      chunks = chunk(source, lang)

      non_blank = &(String.trim(&1) != "")
      chunked = Enum.flat_map(chunks, &String.split(&1.text, "\n"))

      assert Enum.filter(chunked, non_blank) == Enum.filter(lines, non_blank),
             "seed #{seed} (#{lang})"

      Enum.reduce(chunks, 0, fn chunk, previous_end ->
        assert chunk.start_line > previous_end, "seed #{seed} (#{lang})"
        assert chunk.end_line >= chunk.start_line
        # The line numbers are the source's.
        assert Enum.at(lines, chunk.start_line - 1) == hd(String.split(chunk.text, "\n"))
        assert Enum.at(lines, chunk.end_line - 1) == List.last(String.split(chunk.text, "\n"))
        chunk.end_line
      end)
    end
  end

  describe "where a fence ends" do
    # A `#` line is a heading only outside a fence, so the breadcrumb of the
    # text after it tells whether the fence had closed.
    defp crumbs(source), do: source |> chunk() |> Enum.map(& &1.breadcrumb) |> Enum.uniq()

    defp fenced(opener, closer) do
      "# Top\n\n#{paragraph(100)}\n\n#{opener}\n#{paragraph(100)}\n#{closer}\n# Next\n\n#{paragraph(200)}"
    end

    test "a closer is indented at most three columns past its opener" do
      for {opener, closer} <- [
            {"```", "```"},
            {"```", "   ```  "},
            {"  ```", "     ```"},
            {"- ```sh", "  ```"},
            {"1. ~~~", "   ~~~"},
            {"10. ```", "    ```"},
            # A tab runs to the next multiple of four columns.
            {"-\t```", "      ```"},
            {"- ```", "\t ```"}
          ] do
        assert "Next" in crumbs(fenced(opener, closer)), inspect({opener, closer})
      end

      for {opener, closer} <- [
            {"```", "    ```"},
            {"```", "\t```"},
            {"  ```", "      ```"},
            {"- ```", "\t  ```"}
          ] do
        refute "Next" in crumbs(fenced(opener, closer)), inspect({opener, closer})
      end
    end

    test "a list item's inline triple backticks don't open a fence" do
      assert "Next" in crumbs(fenced("- ```mix test``` runs the suite", ""))
    end
  end

  test "a backtick line with a backtick after the fence is inline code, not a fence" do
    source = "```mix test``` runs them.\n\n#{paragraph(80)}\n\n# Real\n\n#{paragraph(80)}\n"

    assert List.last(chunk(source)).breadcrumb == "Real"
  end

  test "a byte-order mark doesn't hide the first heading" do
    assert [%{breadcrumb: "Title", text: "# Title\n\ntext"}] =
             chunk("\uFEFF# Title\n\ntext\n")
  end

  test "a runaway heading is cut in the breadcrumb, not in the text" do
    title = String.duplicate("word ", 2_000)

    assert [first | _] = chunk("# #{title}\n\ntext\n")
    assert String.length(first.breadcrumb) <= 120
    assert first.text =~ String.trim(title)
  end

  # Guards against super-linear work: each of these took the chunker's own
  # loops or regexes, unbounded, far past the timeout on a file at the size cap.
  # Generous: a loaded runner is several times slower, quadratic far more.
  @tag timeout: 120_000
  test "files at the size cap are chunked in linear time" do
    size = 1_999_000
    fill = &String.duplicate(&1, div(size, byte_size(&1)))

    for source <- [
          fill.("\n"),
          "```\n" <> fill.("x\n\n"),
          fill.("# h\n"),
          "# " <> fill.("*a "),
          "# a" <> fill.(" ") <> "#b",
          "# " <> fill.("#") <> "x",
          fill.("`"),
          fill.("word word\n\n")
        ],
        lang <- ["markdown", "text"] do
      assert {:ok, _} = MarkdownImpl.chunk(source, lang)
    end
  end

  test "rejects what TreeSitterImpl rejects" do
    assert MarkdownImpl.chunk(<<0, 1, 2>>, "markdown") == {:error, :binary_content}
    assert MarkdownImpl.chunk(String.duplicate("a", 2_000_001), "text") == {:error, :too_large}
    assert MarkdownImpl.chunk("x", "python") == {:error, :unsupported_language}
  end
end
