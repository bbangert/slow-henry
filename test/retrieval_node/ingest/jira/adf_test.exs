defmodule RetrievalNode.Ingest.Jira.AdfTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Ingest.Jira.Adf
  alias RetrievalNode.Ingest.Scrubber

  defp doc(content), do: %{"type" => "doc", "version" => 1, "content" => content}
  defp text(t, marks \\ []), do: %{"type" => "text", "text" => t, "marks" => marks}
  defp p(inline), do: %{"type" => "paragraph", "content" => inline}
  defp li(blocks), do: %{"type" => "listItem", "content" => blocks}

  test "headings and paragraphs, separated by blank lines" do
    adf =
      doc([
        %{"type" => "heading", "attrs" => %{"level" => 2}, "content" => [text("Context")]},
        p([text("First line"), %{"type" => "hardBreak"}, text("second line")]),
        p([text("Next paragraph")])
      ])

    assert Adf.to_markdown(adf) == "## Context\n\nFirst line\nsecond line\n\nNext paragraph"
  end

  test ":heading_offset pushes headings down, capped at 6" do
    adf =
      doc([
        %{"type" => "heading", "attrs" => %{"level" => 1}, "content" => [text("Top")]},
        %{"type" => "heading", "attrs" => %{"level" => 6}, "content" => [text("Deep")]}
      ])

    assert Adf.to_markdown(adf, heading_offset: 1) == "## Top\n\n###### Deep"
  end

  test "nested bullet and ordered lists" do
    adf =
      doc([
        %{
          "type" => "bulletList",
          "content" => [
            li([p([text("one")])]),
            li([
              p([text("two")]),
              %{
                "type" => "orderedList",
                "attrs" => %{"order" => 3},
                "content" => [li([p([text("three")])]), li([p([text("four")])])]
              }
            ])
          ]
        }
      ])

    assert Adf.to_markdown(adf) == "- one\n- two\n  3. three\n  4. four"
  end

  test "task lists" do
    adf =
      doc([
        %{
          "type" => "taskList",
          "content" => [
            %{"type" => "taskItem", "attrs" => %{"state" => "DONE"}, "content" => [text("ship")]},
            %{"type" => "taskItem", "attrs" => %{"state" => "TODO"}, "content" => [text("test")]}
          ]
        }
      ])

    assert Adf.to_markdown(adf) == "- [x] ship\n- [ ] test"
  end

  test "code blocks keep their language and blank lines" do
    adf =
      doc([
        %{
          "type" => "codeBlock",
          "attrs" => %{"language" => "elixir"},
          "content" => [text("# comment\n\nIO.puts(1)")]
        }
      ])

    assert Adf.to_markdown(adf) == "```elixir\n# comment\n\nIO.puts(1)\n```"
  end

  test "blockquotes, panels, expands and rules" do
    adf =
      doc([
        %{"type" => "blockquote", "content" => [p([text("quoted")]), p([text("again")])]},
        %{
          "type" => "panel",
          "attrs" => %{"panelType" => "info"},
          "content" => [p([text("note")])]
        },
        %{"type" => "expand", "attrs" => %{"title" => "Logs"}, "content" => [p([text("stack")])]},
        %{"type" => "rule"}
      ])

    assert Adf.to_markdown(adf) ==
             "> quoted\n>\n> again\n\n> note\n\nLogs\n\nstack\n\n---"
  end

  test "tables, with a header separator when the first row is header cells" do
    cell = fn type, t -> %{"type" => type, "content" => [p([text(t)])]} end

    adf =
      doc([
        %{
          "type" => "table",
          "content" => [
            %{
              "type" => "tableRow",
              "content" => [cell.("tableHeader", "Region"), cell.("tableHeader", "Node")]
            },
            %{
              "type" => "tableRow",
              "content" => [cell.("tableCell", "eu"), cell.("tableCell", "a|b")]
            }
          ]
        }
      ])

    assert Adf.to_markdown(adf) == "| Region | Node |\n| --- | --- |\n| eu | a\\|b |"
  end

  test "marks leave the text as is; link targets not already shown are listed last" do
    link = &%{"type" => "link", "attrs" => %{"href" => &1}}

    adf =
      doc([
        p([
          text("bold", [%{"type" => "strong"}]),
          text(" "),
          text("docs", [link.("https://x.dev")]),
          text(" again", [link.("https://x.dev")]),
          text(" "),
          text("https://y.dev", [link.("https://y.dev")])
        ]),
        p([text("end")])
      ])

    assert Adf.to_markdown(adf) ==
             "bold docs again https://y.dev\n\nend\n\nLinks:\n- https://x.dev"
  end

  # Whatever is marked, and wherever the mark starts or ends, the text is intact.
  test "no mark splits a run of text" do
    token = "AKIA1234567890ABCDEF"

    for type <- ~w(link strong em strike code underline textColor subsup), at <- 1..19 do
      mark = %{"type" => type, "attrs" => %{"href" => "https://x.dev"}}
      {left, right} = String.split_at(token, at)

      for run <- [[text(left, [mark]), text(right)], [text(left), text(right, [mark])]] do
        {:ok, result} = doc([p(run)]) |> Adf.to_markdown() |> Scrubber.scrub(:jira_project)
        assert [%{secret_type: "aws_access_key_id", match: ^token}] = result.findings
      end
    end
  end

  # The rule: nothing the renderer adds may hide a secret from the scrubber.
  test "no mark, on the key or the value, hides a secret from the scrubber" do
    for mark <- ~w(strong em strike code underline textColor subsup),
        {key_marks, value_marks} <- [{[mark], []}, {[], [mark]}, {[mark], [mark]}] do
      marked = fn t, types -> text(t, Enum.map(types, &%{"type" => &1})) end

      rendered =
        Adf.to_markdown(
          doc([
            p([
              marked.("password:", key_marks),
              text(" "),
              marked.("hunter2hunter2", value_marks)
            ])
          ])
        )

      assert [%{secret_type: "generic_secret"}] = Scrubber.regex_scan(rendered), rendered
    end
  end

  test "no structure between a key and its value hides a secret from the scrubber" do
    secret = "hunter2hunter2"
    node = fn type, content -> %{"type" => type, "content" => content} end

    titled =
      &%{"type" => &1, "attrs" => %{"title" => "password:"}, "content" => [p([text(secret)])]}

    code = &%{"type" => "codeBlock", "attrs" => %{"language" => &1}, "content" => [text(secret)]}
    link = [%{"type" => "link", "attrs" => %{"href" => "https://x.dev/a_(b) c"}}]
    task = &%{"type" => "taskItem", "attrs" => %{}, "content" => [text(&1)]}
    two = [p([text("password:")]), p([text(secret)])]

    docs = %{
      "expand" => [titled.("expand")],
      "nestedExpand" => [titled.("nestedExpand")],
      "link, colon outside" => [p([text("password", link), text(": " <> secret)])],
      "link, colon inside" => [p([text("password:", link), text(" " <> secret)])],
      "linked value" => [p([text("password: "), text(secret, link)])],
      "paragraphs" => two,
      "panel" => [node.("panel", two)],
      "blockquote" => [node.("blockquote", two)],
      "heading, then quote" => [
        node.("heading", [text("password:")]),
        node.("blockquote", [p([text(secret)])])
      ],
      "headings" => [node.("heading", [text("password:")]), node.("heading", [text(secret)])],
      "bullets" => [node.("bulletList", Enum.map(two, &li([&1])))],
      "numbers" => [node.("orderedList", Enum.map(two, &li([&1])))],
      "nested list" => [
        node.("bulletList", [li([hd(two), node.("orderedList", [li([p([text(secret)])])])])])
      ],
      "tasks" => [node.("taskList", [task.("password:"), task.(secret)])],
      "decisions" => [node.("decisionList", [task.("password:"), task.(secret)])],
      "code block" => [hd(two), code.(nil)],
      "code block with a language" => [hd(two), code.("javascript")],
      "table" => [node.("table", [node.("tableRow", Enum.map(two, &node.("tableCell", [&1])))])]
    }

    # Any of them can also sit in a table cell, flattened to one line.
    cell = fn content -> [node.("table", [node.("tableRow", [node.("tableCell", content)])])] end
    docs = Enum.flat_map(docs, fn {n, c} -> [{n, c}, {n <> ", in a cell", cell.(c)}] end)

    for {name, content} <- docs do
      {:ok, result} = content |> doc() |> Adf.to_markdown() |> Scrubber.scrub(:jira_project)
      refute result.redacted_content =~ secret, name
    end
  end

  test "inline nodes: mention, emoji, inline card, status, date" do
    adf =
      doc([
        p([
          %{"type" => "mention", "attrs" => %{"id" => "1", "text" => "@Ada"}},
          text(" "),
          %{"type" => "emoji", "attrs" => %{"shortName" => ":tada:"}},
          text(" "),
          %{"type" => "inlineCard", "attrs" => %{"url" => "https://jira/CLOUD-1"}},
          text(" "),
          %{"type" => "status", "attrs" => %{"text" => "DONE"}},
          text(" "),
          %{"type" => "date", "attrs" => %{"timestamp" => "1767225600000"}}
        ])
      ])

    assert Adf.to_markdown(adf) == "@Ada :tada: https://jira/CLOUD-1 [DONE] 2026-01-01"
  end

  test "media is dropped; an unknown node keeps its text" do
    adf =
      doc([
        %{
          "type" => "mediaSingle",
          "content" => [%{"type" => "media", "attrs" => %{"id" => "x"}}]
        },
        %{"type" => "someFutureBlock", "content" => [p([text("kept")])]},
        %{"type" => "someFutureInline", "content" => [text("also kept")]}
      ])

    assert Adf.to_markdown(adf) == "kept\n\nalso kept"
  end

  test "nested task lists are indented" do
    item = fn t -> %{"type" => "taskItem", "attrs" => %{}, "content" => [text(t)]} end
    list = fn content -> %{"type" => "taskList", "content" => content} end
    adf = doc([list.([item.("outer"), list.([item.("inner")])])])

    assert Adf.to_markdown(adf) == "- [ ] outer\n  - [ ] inner"
  end

  test "code holding backticks can't close its own block" do
    adf = doc([%{"type" => "codeBlock", "content" => [text("```\nnested\n```")]}])

    assert Adf.to_markdown(adf) == "````\n```\nnested\n```\n````"
  end

  test "block task items keep their checkbox and their paragraphs" do
    item = %{
      "type" => "blockTaskItem",
      "attrs" => %{"state" => "DONE"},
      "content" => [p([text("one")]), p([text("two")])]
    }

    assert Adf.to_markdown(doc([%{"type" => "taskList", "content" => [item]}])) ==
             "- [x] one\n\n  two"
  end

  test "a media caption is kept" do
    caption = %{"type" => "caption", "content" => [text("the failing graph")]}
    media = %{"type" => "media", "attrs" => %{"id" => "x"}}
    adf = doc([%{"type" => "mediaSingle", "content" => [media, caption]}])

    assert Adf.to_markdown(adf) == "the failing graph"
  end

  test "a list item's further blocks and code lines are indented under its marker" do
    code = %{"type" => "codeBlock", "content" => [text("a\n\nb")]}

    adf =
      doc([
        %{
          "type" => "orderedList",
          "attrs" => %{"order" => 10},
          "content" => [li([p([text("run")]), code])]
        }
      ])

    assert Adf.to_markdown(adf) == "10. run\n    ```\n    a\n\n    b\n    ```"
  end

  test "nil and plain strings" do
    assert Adf.to_markdown(nil) == ""
    assert Adf.to_markdown("  plain text  ") == "plain text"
  end
end
