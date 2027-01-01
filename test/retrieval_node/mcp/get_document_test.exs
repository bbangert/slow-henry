defmodule RetrievalNode.MCP.GetDocumentTest do
  use RetrievalNode.DataCase, async: true

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, PendingChunks}
  alias RetrievalNode.MCP.Tools.{GetDocument, GetFile, SemanticSearch}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  defp source(type, name, attrs \\ %{}) do
    Repo.insert!(
      struct!(%Source{source_type: type, name: name, identifier: "#{type}:#{name}"}, attrs)
    )
  end

  # Through the real pipeline, so the chunks are what a sync leaves.
  defp index(row) do
    {:ok, [id]} = PendingChunks.insert_raw_all([row])
    {:ok, %{action: :indexed} = summary} = PendingChunk |> Repo.get!(id) |> FileIngest.apply()
    summary
  end

  defp index_pull(source, number, text) do
    metadata = %{"name" => "PR ##{number}", "pr" => number, "author" => "alice"}
    source |> GitHubDocs.row("pulls", number, text, metadata) |> index()
  end

  defp index_other(source, kind, id_field, id, text) do
    index(%{
      source: kind,
      source_id: source.id,
      source_type: to_string(source.source_type),
      lang: "markdown",
      natural_key: "#{kind}:#{id}",
      content_hash: "hash-#{id}",
      raw_content: text,
      metadata: %{id_field => id, "url" => "https://example.test/#{id}"}
    })
  end

  # As indexed by another version, or in another order.
  defp insert_chunk(source, text, metadata) do
    Repo.insert!(%Chunk{
      source_id: source.id,
      source_type: source.source_type,
      chunk_key: "k#{metadata["chunk_index"]}",
      content_hash: "h",
      content: text,
      context_breadcrumb: "",
      metadata: metadata
    })
  end

  defp long_text do
    "# Title\n\n" <>
      Enum.map_join(1..12, "\n\n", fn n ->
        "## Part #{n}\n\nPart #{n} says: " <> String.duplicate("words of part #{n} ", 40)
      end)
  end

  defp ok(params), do: run(GetDocument, params, false) |> Jason.decode!()
  defp err(params), do: run(GetDocument, params, true)

  defp run(tool, params, error?) do
    assert {:reply, %Response{isError: ^error?, content: [%{"text" => text}]}, _frame} =
             tool.execute(params, Frame.new())

    text
  end

  test "returns a pull request whole, from its path and repo in a search hit" do
    source = source(:git_repo, "acme/app")
    text = long_text()
    assert %{chunks: chunks} = index_pull(source, 12, text)
    assert chunks > 1

    %{"results" => [hit | _]} =
      SemanticSearch |> run(%{query: "words of part 7"}, false) |> Jason.decode!()

    assert %{"content" => content, "metadata" => metadata} =
             document = ok(%{id: hit["metadata"]["path"], repo: hit["repo"]})

    assert String.trim(content) == String.trim(text)
    assert document["id"] == ".git/pulls/12"
    assert document["repo"] == "acme/app"
    assert document["source_type"] == "git_repo"

    # What tells the document, and nothing of the chunk that happens to be first.
    assert metadata == %{
             "path" => ".git/pulls/12",
             "name" => "PR #12",
             "pr" => 12,
             "author" => "alice"
           }
  end

  test "serves issues and releases by their paths" do
    source = source(:git_repo, "acme/app")

    for {kind, id} <- [{"issues", 7}, {"releases", 123_456}] do
      source |> GitHubDocs.row(kind, id, "# #{kind} text", %{"name" => "x"}) |> index()
      assert %{"content" => content} = ok(%{id: ".git/#{kind}/#{id}", repo: "acme/app"})
      assert content =~ "#{kind} text"
    end
  end

  test "a GitHub document is that of the repo asked for" do
    for name <- ["acme/one", "acme/two"],
        do: :git_repo |> source(name) |> index_pull(1, "# Of #{name}")

    assert %{"content" => "# Of acme/two"} = ok(%{id: ".git/pulls/1", repo: "acme/two"})
    assert err(%{id: ".git/pulls/1"}) =~ "repo is required"
    assert err(%{id: ".git/pulls/1", repo: "acme/none"}) =~ "repo not found"
    assert err(%{id: ".git/pulls/2", repo: "acme/one"}) =~ "document not found"
  end

  test "a repo whose mirror has another slug goes by the slug" do
    source = source(:git_repo, "acme/app", %{config: %{"mirror_slug" => "other"}})
    index_pull(source, 3, "# Three")

    assert %{"repo" => "other"} = ok(%{id: ".git/pulls/3", repo: "other"})
  end

  test "returns a Jira issue by its key and a Drive doc by its id, with or without repo" do
    jira = source(:jira_project, "PROJ")
    drive = source(:drive_folder, "Google Drive")
    index_other(jira, "jira", "issue_key", "PROJ-1", "# PROJ-1: Broken\n\nThe body.")
    index_other(drive, "drive", "doc_id", "1aBcD_x", "# Handbook\n\nOn leave.")

    assert %{"content" => "# PROJ-1: Broken\n\nThe body.", "repo" => "PROJ"} =
             document = ok(%{id: "PROJ-1"})

    assert document["source_type"] == "jira_project"
    assert document["metadata"]["url"] == "https://example.test/PROJ-1"
    assert ok(%{id: "PROJ-1", repo: "PROJ"}) == document

    assert %{"content" => "# Handbook\n\nOn leave."} = ok(%{id: "1aBcD_x"})
    assert err(%{id: "1aBcD_x", repo: "PROJ"}) =~ "document not found"
  end

  test "of two sources that have a document, the first by name is taken, or the one asked for" do
    for name <- ["B", "A"],
        do: :drive_folder |> source(name) |> index_other("drive", "doc_id", "d1", "# In #{name}")

    assert %{"content" => "# In A", "repo" => "A"} = ok(%{id: "d1"})
    assert %{"content" => "# In B", "repo" => "B"} = ok(%{id: "d1", repo: "B"})
  end

  test "no line is lost or repeated where a long table or code block was split" do
    table = Enum.map_join(1..300, "\n", &"| row #{&1} | some cell text |")
    code = Enum.map_join(1..300, "\n", &"  call(#{&1})#{if rem(&1, 9) == 0, do: "\n\n"}")
    text = "# Long\n\n| a | b |\n| - | - |\n#{table}\n\n```sh\n#{code}\n```\n\nThe end."
    source = source(:git_repo, "acme/app")
    assert %{chunks: chunks} = index_pull(source, 5, text)
    assert chunks > 5

    lines = fn text -> text |> String.split("\n") |> Enum.reject(&(String.trim(&1) == "")) end
    assert %{"content" => content} = ok(%{id: ".git/pulls/5", repo: "acme/app"})
    assert lines.(content) == lines.(text)
  end

  test "secrets are redacted in what it returns" do
    jira = source(:jira_project, "PROJ")
    secret = "ghp_" <> String.duplicate("a1B2", 9)
    index_other(jira, "jira", "issue_key", "PROJ-9", "# PROJ-9\n\nUse #{secret} to log in.")

    assert %{"content" => content} = ok(%{id: "PROJ-9"})
    assert content =~ "[REDACTED"
    refute content =~ secret
  end

  test "what was indexed when the scan found less is scrubbed when it is returned" do
    secret = "ghp_" <> String.duplicate("a1B2", 9)

    for {type, field, id} <- [
          {:jira_project, "issue_key", "PROJ-9"},
          {:drive_folder, "doc_id", "d1"},
          {:git_repo, "path", ".git/pulls/9"}
        ] do
      type |> source("old") |> insert_chunk("Use #{secret} to log in.", %{field => id})

      assert %{"content" => "Use [REDACTED:" <> rest} = ok(%{id: id, repo: "old"})
      assert rest =~ "to log in."
      refute rest =~ secret
    end
  end

  test "a document that can't be scanned is withheld" do
    :jira_project
    |> source("PROJ")
    |> insert_chunk(String.duplicate("words ", 1_000_000), %{"issue_key" => "PROJ-1"})

    assert err(%{id: "PROJ-1"}) =~ "withheld"
  end

  test "chunks go by their position, whatever the order they were written in" do
    source = source(:drive_folder, "Google Drive")

    for {text, index} <- [{"eleventh", 10}, {"first", 0}, {"third", 2}],
        do: insert_chunk(source, text, %{"doc_id" => "d1", "chunk_index" => index})

    assert %{"content" => "first\n\nthird\n\neleventh"} = ok(%{id: "d1"})
  end

  test "documents of an inactive or denied source can't be reached" do
    for {name, attrs} <- [{"off", %{active: false}}, {"denied", %{policy: :deny}}] do
      :git_repo |> source(name, attrs) |> index_pull(1, "# Hidden")
      assert err(%{id: ".git/pulls/1", repo: name}) =~ "repo not found"

      :jira_project |> source(name, attrs) |> index_other("jira", "issue_key", "#{name}-1", "x")
      assert err(%{id: "#{name}-1"}) =~ "document not found"
    end
  end

  test "a file of a repository is not served, and get_file sends its caller here" do
    source = source(:git_repo, "acme/app")
    insert_chunk(source, "code", %{"path" => "lib/a.ex"})

    assert err(%{id: "lib/a.ex", repo: "acme/app"}) =~ "get_file"

    assert run(GetFile, %{repo: "acme/app", path: ".git/pulls/1"}, true) =~ "get_document"
  end

  test "bad arguments are refused before any query" do
    assert err(%{id: "  "}) =~ "id must not be blank"
    assert err(%{id: "a\0b"}) =~ "invalid id"
    assert err(%{id: <<255>>}) =~ "invalid id"
    assert err(%{id: String.duplicate("a", 257)}) =~ "id too long"
    assert err(%{id: 5}) =~ "id must be a string"
    assert err(%{id: "PROJ-1", repo: ""}) =~ "repo must not be blank"
  end
end
