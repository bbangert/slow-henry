defmodule RetrievalNode.MCP.ListReleasesTest do
  use RetrievalNode.DataCase, async: true

  alias Anubis.Server.{Frame, Response}
  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, PendingChunks}
  alias RetrievalNode.MCP.Tools.{GetDocument, ListReleases}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{PendingChunk, Source}

  defp source(name, attrs \\ %{}) do
    Repo.insert!(
      struct!(%Source{source_type: :git_repo, name: name, identifier: "git:#{name}"}, attrs)
    )
  end

  # Through the real pipeline, with the metadata that `Ingest.Releases` gives.
  defp index(source, id, tag, published_at, text \\ "# Notes", extra \\ %{}) do
    metadata =
      Map.merge(
        %{
          "name" => "Release #{tag}",
          "release" => tag,
          "url" => "https://github.com/acme/app/releases/tag/#{tag}",
          "published_at" => published_at,
          "author" => "alice",
          "revision" => "r"
        },
        extra
      )

    index_row(GitHubDocs.row(source, "releases", id, text, metadata))
  end

  defp index_row(row) do
    {:ok, [id]} = PendingChunks.insert_raw_all([row])
    {:ok, %{action: :indexed} = summary} = PendingChunk |> Repo.get!(id) |> FileIngest.apply()
    summary
  end

  defp ok(params, tool \\ ListReleases), do: tool |> run(params, false) |> Jason.decode!()
  defp err(params), do: run(ListReleases, params, true)

  defp run(tool, params, error?) do
    assert {:reply, %Response{isError: ^error?, content: [%{"text" => text}]}, _frame} =
             tool.execute(params, Frame.new())

    text
  end

  defp tags(params), do: for(release <- ok(params)["releases"], do: release["release"])

  test "lists a repo's releases, latest published first, and nothing else" do
    source = source("acme/app")
    # Neither the ids nor the order of indexing are that of publication.
    index(source, 30, "v1.0", "2026-01-01T00:00:00Z")
    index(source, 9, "v2.0", "2026-03-01T00:00:00Z")
    index(source, 200, "v2.0-rc", "2026-02-01T00:00:00Z", "# RC", %{"prerelease" => true})
    index_row(GitHubDocs.row(source, "pulls", 1, "# PR", %{"name" => "PR #1"}))
    "acme/other" |> source() |> index(5, "v9", "2026-04-01T00:00:00Z")

    assert %{"repo" => "acme/app", "truncated" => false, "releases" => [latest, rc, _first]} =
             ok(%{repo: "acme/app"})

    assert latest == %{
             "id" => ".git/releases/9",
             "release" => "v2.0",
             "url" => "https://github.com/acme/app/releases/tag/v2.0",
             "published_at" => "2026-03-01T00:00:00Z",
             "author" => "alice",
             "prerelease" => false
           }

    assert %{"release" => "v2.0-rc", "prerelease" => true} = rc
    assert tags(%{repo: "acme/app"}) == ["v2.0", "v2.0-rc", "v1.0"]
  end

  test "a release of many chunks is listed once, and its id is good for get_document" do
    text = "# Big\n\n" <> Enum.map_join(1..300, "\n", &"- ##{&1} Title of change number #{&1}")
    assert %{chunks: chunks} = index(source("acme/app"), 7, "v1", "2026-01-01T00:00:00Z", text)
    assert chunks > 1

    assert %{"releases" => [%{"id" => id}]} = ok(%{repo: "acme/app"})
    assert %{"content" => content} = ok(%{id: id, repo: "acme/app"}, GetDocument)
    assert content =~ "- #300 Title"

    # In whichever chunk a pull request is.
    for pr <- 1..300, do: assert(tags(%{repo: "acme/app", pr: pr}) == ["v1"])
  end

  test "with pr, only the releases that list it" do
    source = source("acme/app")
    pulls = &"# R\n\nSee #77.\n\n## Pull requests\n\n#{&1}"
    index(source, 1, "v1", "2026-01-01T00:00:00Z", pulls.("- #12 Fix login\n- #7"))
    index(source, 2, "v2", "2026-02-01T00:00:00Z", pulls.("- #123 Like #12\n- #5 x - #12 y"))
    index(source, 3, "v3", "2026-03-01T00:00:00Z", pulls.("- #12 Fix login"))

    assert tags(%{repo: "acme/app", pr: 12}) == ["v3", "v1"]
    assert tags(%{repo: "acme/app", pr: 123}) == ["v2"]
    # The title may be missing.
    assert tags(%{repo: "acme/app", pr: 7}) == ["v1"]
    assert ok(%{repo: "acme/app", pr: 77})["releases"] == []
    assert ok(%{repo: "acme/app", pr: 1})["releases"] == []
  end

  test "limit counts releases, and truncated tells of more" do
    source = source("acme/app")
    for n <- 1..31, do: index(source, n, "v#{n}", "2026-01-#{String.pad_leading("#{n}", 2, "0")}")

    assert %{"truncated" => true, "releases" => releases} = ok(%{repo: "acme/app"})
    assert length(releases) == 30
    assert %{"truncated" => true} = ok(%{repo: "acme/app", limit: 2})
    assert tags(%{repo: "acme/app", limit: 2}) == ["v31", "v30"]
    assert %{"truncated" => false, "releases" => all} = ok(%{repo: "acme/app", limit: 31})
    assert length(all) == 31
  end

  test "a release without a date comes last, and one whose tag was redacted has no url" do
    source = source("acme/app")

    row =
      GitHubDocs.row(source, "releases", 1, "x", %{
        "name" => "Release",
        "release" => "[REDACTED]",
        "published_at" => "",
        "author" => "bob"
      })

    index_row(row)
    index(source, 2, "v1", "2026-01-01T00:00:00Z")

    assert %{"releases" => [%{"release" => "v1"}, redacted]} = ok(%{repo: "acme/app"})
    assert %{"release" => "[REDACTED]", "url" => nil, "id" => ".git/releases/1"} = redacted
  end

  test "a repo without releases has an empty list; one that can't be reached is an error" do
    source("acme/app")

    assert ok(%{repo: "acme/app"}) == %{
             "repo" => "acme/app",
             "releases" => [],
             "truncated" => false
           }

    for {name, attrs} <- [{"off", %{active: false}}, {"denied", %{policy: :deny}}] do
      name |> source(attrs) |> index(1, "v1", "2026-01-01T00:00:00Z")
      assert err(%{repo: name}) =~ "repo not found"
    end

    source("PROJ", %{source_type: :jira_project})
    assert err(%{repo: "PROJ"}) =~ "repo not found"
    assert err(%{repo: "acme/none"}) =~ "repo not found"
  end

  test "a repo goes by the slug of its mirror" do
    "acme/app"
    |> source(%{config: %{"mirror_slug" => "other"}})
    |> index(1, "v1", "2026-01-01T00:00:00Z")

    assert tags(%{repo: "other"}) == ["v1"]
    assert err(%{repo: "acme/app"}) =~ "repo not found"
  end

  test "bad arguments are refused" do
    assert err(%{repo: " "}) =~ "repo must not be blank"
    assert err(%{repo: "a\0b"}) =~ "invalid repo"
    for pr <- [0, -1, "1"], do: assert(err(%{repo: "a", pr: pr}) =~ "pr must be")
    for limit <- [0, 501, "5"], do: assert(err(%{repo: "a", limit: limit}) =~ "limit must be")
  end
end
