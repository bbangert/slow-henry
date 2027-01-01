defmodule RetrievalNode.Ingest.Workers.IssueSyncTest do
  # async: false — application env (token, Req.Test plug), and owner processes
  # that share the SQL sandbox. What it shares with `PullRequestSync` (the cursor,
  # rate limits, what is left out of a discussion) is tested there.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.GitHub.Cooldown
  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, PendingChunks, Rechunk, SyncCursor}
  alias RetrievalNode.Ingest.Workers.{IssueSync, PullRequestSync, SyncScheduler}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @on %{"issues" => true}

  setup do
    options = [plug: {Req.Test, __MODULE__}]

    for {key, value} <- [github: [token: "test-token"], github_req_options: options] do
      prev = Application.get_env(:retrieval_node, key, [])
      Application.put_env(:retrieval_node, key, value)
      on_exit(fn -> Application.put_env(:retrieval_node, key, prev) end)
    end

    Cooldown.clear()
    on_exit(&Cooldown.clear/0)
    %{source: source!("app", @on)}
  end

  defp source!(name, config) do
    Repo.insert!(%Source{
      source_type: :git_repo,
      name: name,
      identifier: "https://github.com/acme/#{name}.git",
      config: config
    })
  end

  defp configure!(source, config),
    do: source |> Repo.reload!() |> Ecto.Changeset.change(config: config) |> Repo.update!()

  defp user(login, type \\ "User"), do: %{"login" => login, "__typename" => type}

  defp ago(days), do: "#{Date.add(Date.utc_today(), -days)}T12:00:00Z"

  defp open(number, updated, extra \\ %{}) do
    Map.merge(
      %{
        "__typename" => "Issue",
        "id" => "I_#{number}",
        "number" => number,
        "title" => "Problem #{number}",
        "body" => "How #{number}.",
        "url" => "https://github.com/acme/app/issues/#{number}",
        "state" => "OPEN",
        "stateReason" => nil,
        "createdAt" => "2025-12-31T00:00:00Z",
        "closedAt" => nil,
        "updatedAt" => updated,
        "author" => user("alice"),
        "labels" => %{"nodes" => []},
        "assignees" => %{"nodes" => []},
        "comments" => %{"nodes" => []}
      },
      extra
    )
  end

  defp closed(number, updated, closed, extra \\ %{}) do
    ended = %{"state" => "CLOSED", "stateReason" => "COMPLETED", "closedAt" => closed}
    open(number, updated, Map.merge(ended, extra))
  end

  # A repository that answers the queries for issues as GitHub does: two per page, only
  # with the fields asked for, and never more than `most` comments at once.
  defp serve(issues, most \\ 100) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"query" => query, "variables" => variables} = Jason.decode!(body)

      if (variables["comments"] || 0) > most,
        do: Plug.Conn.send_resp(conn, 504, ""),
        else: Req.Test.json(conn, %{"data" => answer(query, variables, issues)})
    end)
  end

  defp answer(query, %{"ids" => ids} = variables, issues) do
    [_, fields] = String.split(query, "... on Issue {")
    [_, comment_fields] = String.split(fields, "comments(")
    # A token that may only read issues is enough.
    refute query =~ ~r/pull|review/i
    # GitHub may refuse a variable the query doesn't declare.
    for {name, _} <- variables, do: assert(query =~ "$#{name}: ")
    from = String.to_integer(variables["commentsAfter"] || "0")

    nodes =
      for id <- ids do
        issue = Enum.find(issues, &(&1["id"] == id))
        comments = issue["comments"]["nodes"]
        to = from + variables["comments"]
        info = %{"hasNextPage" => to < length(comments), "endCursor" => "#{to}"}

        page =
          asked(
            %{"nodes" => Enum.slice(comments, from..(to - 1)//1), "pageInfo" => info},
            comment_fields
          )

        issue |> Map.put("comments", page) |> asked(fields)
      end

    %{"nodes" => nodes}
  end

  defp answer(query, %{"states" => ["OPEN", "CLOSED"]} = variables, issues) do
    assert query =~ "items: issues("

    sorted =
      case variables["order"] do
        %{"field" => "UPDATED_AT", "direction" => "DESC"} ->
          Enum.sort_by(issues, & &1["updatedAt"], :desc)

        %{"field" => "CREATED_AT", "direction" => "ASC"} ->
          Enum.sort_by(issues, & &1["number"])
      end

    from = String.to_integer(variables["after"] || "0")
    info = %{"hasNextPage" => from + 2 < length(issues), "endCursor" => "#{from + 2}"}
    fields = ~w(id number state updatedAt closedAt author)
    nodes = sorted |> Enum.slice(from, 2) |> Enum.map(&Map.take(&1, fields))
    %{"repository" => %{"items" => %{"nodes" => nodes, "pageInfo" => info}}}
  end

  defp asked(node, fields), do: Map.filter(node, fn {key, _} -> fields =~ ~r/\b#{key}\b/ end)

  defp sync(source), do: perform_job(IssueSync, %{"source_id" => source.id})

  defp staged(source),
    do: Repo.all(from p in PendingChunk, where: p.source_id == ^source.id, order_by: p.id)

  # What the last sync staged, now applied: each number and what came of it.
  defp changes(source) do
    for row <- staged(source) do
      same? = FileIngest.apply(row, []) == {:skipped, :unchanged}
      PendingChunks.delete_by_ids([row.id])
      {Path.basename(row.metadata["path"]), if(same?, do: "same", else: row.status)}
    end
  end

  defp chunks(source), do: Repo.all(from c in Chunk, where: c.source_id == ^source.id)

  test "stages every issue, open or closed, whoever opened it", %{source: source} do
    comments = [
      %{"body" => "Same here", "author" => user("bob")},
      %{"body" => "Stale", "author" => user("stale", "Bot")},
      %{"body" => "Spam", "author" => user("eve"), "isMinimized" => true}
    ]

    serve([
      open(3, "2026-02-03T00:00:00Z", %{
        "labels" => %{"nodes" => [%{"name" => "bug"}, %{"name" => "help wanted"}]},
        "assignees" => %{"nodes" => [user("carol"), user("dan")]},
        "comments" => %{"nodes" => comments}
      }),
      closed(2, "2026-02-02T00:00:00Z", "2026-01-15T00:00:00Z", %{
        "stateReason" => "NOT_PLANNED",
        "author" => nil
      }),
      closed(1, "2026-02-01T00:00:00Z", "2026-01-01T00:00:00Z", %{
        "stateReason" => nil,
        "body" => nil,
        "author" => user("sentry", "Bot")
      })
    ])

    assert :ok = sync(source)
    assert [open, closed, old] = staged(source)

    assert open.raw_content == """
           # Problem 3

           Issue #3 in acme/app by @alice, opened 2025-12-31
           Labels: bug, help wanted
           Assignees: @carol, @dan

           How 3.

           ## Comments

           **@bob:** Same here
           """

    # The labels are free text, which is only scrubbed in the document.
    assert open.metadata == %{
             "path" => ".git/issues/3",
             "name" => "Issue #3 [open]",
             "issue" => 3,
             "url" => "https://github.com/acme/app/issues/3",
             "state" => "open",
             "updated_at" => "2026-02-03T00:00:00Z",
             "author" => "alice",
             "assignees" => ["carol", "dan"]
           }

    header =
      "Issue #2 in acme/app by @ghost, opened 2025-12-31, closed 2026-01-15 as not planned\n"

    assert closed.raw_content =~ header

    assert %{
             "name" => "Issue #2 [closed]",
             "state" => "closed",
             "state_reason" => "not_planned",
             "closed_at" => "2026-01-15T00:00:00Z"
           } = closed.metadata

    refute is_map_key(closed.metadata, "updated_at")

    assert old.raw_content ==
             "# Problem 1\n\nIssue #1 in acme/app by @sentry, opened 2025-12-31, closed 2026-01-01\n"

    refute is_map_key(old.metadata, "state_reason")
    assert SyncCursor.get(source.id, "issues") == %{"watermark" => "2026-02-03T00:00:00Z"}
  end

  test "a discussion too costly to fetch at once is fetched in parts", %{source: source} do
    comments = for n <- 1..25, do: %{"body" => "comment #{n}.", "author" => user("bob")}
    labels = %{"nodes" => [%{"name" => "bug"}]}
    issue = %{"comments" => %{"nodes" => comments}, "labels" => labels}
    serve([open(1, "2026-02-01T00:00:00Z", issue)], 10)
    assert :ok = sync(source)
    assert [%{raw_content: text}] = staged(source)
    found = Regex.scan(~r/comment (\d+)\./, text, capture: :all_but_first)
    assert List.flatten(found) == Enum.map(1..25, &Integer.to_string/1)
    assert text =~ "Labels: bug\n"
  end

  test "follows an issue that is closed and reopened", %{source: source} do
    serve([open(1, "2026-02-01T00:00:00Z")])
    assert :ok = sync(source)
    assert changes(source) == [{"1", "raw"}]

    serve([closed(1, "2026-02-02T00:00:00Z", "2026-02-02T00:00:00Z")])
    assert :ok = sync(source)
    assert changes(source) == [{"1", "raw"}]
    assert [%{metadata: %{"state" => "closed"}}] = chunks(source)

    serve([open(1, "2026-02-03T00:00:00Z", %{"stateReason" => "REOPENED"})])
    assert :ok = sync(source)
    assert changes(source) == [{"1", "raw"}]
    assert [%{metadata: %{"state" => "open"} = metadata}] = chunks(source)
    refute is_map_key(metadata, "closed_at")
  end

  test "nothing of a secret in a title, a label or a comment is indexed", %{source: source} do
    key = "AKIA1234567890ABCDEF"
    texts = %{"title" => "Leaked #{key}", "labels" => %{"nodes" => [%{"name" => key}]}}
    comments = %{"comments" => %{"nodes" => [%{"body" => key, "author" => user("bob")}]}}
    serve([open(1, "2026-02-01T00:00:00Z", Map.merge(texts, comments))])
    assert :ok = sync(source)
    assert changes(source) == [{"1", "raw"}]

    assert [_ | _] = chunks = chunks(source)
    assert Enum.any?(chunks, &(&1.context_breadcrumb =~ "Issue #1"))
    refute inspect(chunks, limit: :infinity, printable_limit: :infinity) =~ key
  end

  test "max_age counts from when one was closed or, if open, updated", %{source: source} do
    serve([
      open(1, ago(1)),
      # Commented on lately, but closed long ago.
      closed(2, ago(2), ago(400)),
      closed(3, ago(3), ago(20)),
      open(4, ago(40)),
      closed(5, ago(50), ago(50)),
      # GitHub gives no date: too old for any `max_age`.
      closed(6, ago(60), nil)
    ])

    steps = [
      {@on, for(n <- 1..6, do: {"#{n}", "raw"})},
      # 1 is as old as the watermark: it is read again.
      {Map.put(@on, "max_age", "30d"), for(n <- [2, 4, 5, 6], do: {"#{n}", "deleted"})},
      {Map.put(@on, "max_age", "45d"), [{"3", "same"}, {"4", "raw"}]}
    ]

    for {config, expected} <- steps do
      source = configure!(source, config)
      assert :ok = sync(source)
      assert source |> changes() |> List.delete({"1", "same"}) |> Enum.sort() == expected
    end

    numbers = for c <- chunks(source), uniq: true, do: c.metadata["issue"]
    assert Enum.sort(numbers) == [1, 3, 4]
  end

  test "the two kinds of a source don't touch each other's documents", %{source: source} do
    rows =
      for kind <- ~w(issues pulls),
          do: GitHubDocs.row(source, kind, 1, "text", %{"name" => "x", "merged_at" => ago(9)})

    {:ok, _} = PendingChunks.insert_raw_all(rows)
    changes(source)
    both = %{"issues" => %{"watermark" => "x"}, "pull_requests" => %{"watermark" => "y"}}
    SyncCursor.put!(source.id, both)

    # No stub: GitHub is not asked.
    source = configure!(source, %{"pull_requests" => true})
    assert :ok = sync(source)
    assert changes(source) == [{"1", "deleted"}]
    assert [%{metadata: %{"path" => ".git/pulls/1"}}] = chunks(source)
    assert :ok = sync(source)
    assert SyncCursor.state!(source.id).cursor == %{"pull_requests" => %{"watermark" => "y"}}
  end

  test "the option decides which sources cron, a manual sync and a re-chunk take",
       %{source: on} do
    pulls = source!("pulls", %{"pull_requests" => true})
    leftover = source!("leftover", %{})
    SyncCursor.put!(leftover.id, %{"issues" => %{}})

    queued = fn worker ->
      ids = for job <- all_enqueued(worker: worker), do: job.args["source_id"]
      Repo.delete_all(where(Oban.Job, worker: ^inspect(worker)))
      Enum.sort(ids)
    end

    expected = Enum.sort([on.id, leftover.id])
    assert :ok = perform_job(SyncScheduler, %{"kind" => "git_issues"})
    assert queued.(IssueSync) == expected
    assert queued.(PullRequestSync) == []

    for source <- [on, pulls, leftover], do: {:ok, %{}} = Inventory.enqueue_sync(source)
    assert queued.(IssueSync) == expected
    assert queued.(PullRequestSync) == [pulls.id]

    assert {:ok, %{enqueued: _}} = Rechunk.run()
    assert queued.(IssueSync) == expected
    assert queued.(PullRequestSync) == [pulls.id]
  end

  test "a re-chunk stages them all again with force, and says why it can't",
       %{source: source} do
    issues = for n <- 1..3, do: open(n, "2026-02-0#{n}T00:00:00Z")
    serve(issues)
    SyncCursor.put!(source.id, %{"issues" => %{"watermark" => "2026-03-01T00:00:00Z"}})
    job = Oban.insert!(IssueSync.new(%{"source_id" => source.id, "rechunk" => true}))
    assert :ok = IssueSync.perform(job)
    assert for(%{force: true} = row <- staged(source), do: row.metadata["issue"]) == [1, 2, 3]

    Application.put_env(:retrieval_node, :github, [])
    log = capture_log(fn -> assert {:cancel, {:not_configured, _}} = sync(source) end)
    assert log =~ "source=app issues not synced: credentials missing, connect a GitHub App"
  end
end
