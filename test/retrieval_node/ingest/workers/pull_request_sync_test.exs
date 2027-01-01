defmodule RetrievalNode.Ingest.Workers.PullRequestSyncTest do
  # async: false — application env (token, Req.Test plug), and owner processes
  # that share the SQL sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, PendingChunks, Rechunk, SyncCursor}
  alias RetrievalNode.Ingest.Workers.{PullRequestSync, RepoSync, SyncScheduler}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @on %{"pull_requests" => true}

  setup do
    for {key, value} <- [
          github: [token: "test-token"],
          github_req_options: [plug: {Req.Test, __MODULE__}]
        ] do
      prev = Application.get_env(:retrieval_node, key, [])
      Application.put_env(:retrieval_node, key, value)
      on_exit(fn -> Application.put_env(:retrieval_node, key, prev) end)
    end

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

  defp user(login, type \\ "User"), do: %{"login" => login, "__typename" => type}

  defp pr(number, updated, extra \\ %{}) do
    Map.merge(
      %{
        "number" => number,
        "title" => "Change #{number}",
        "body" => "Why #{number}.",
        "url" => "https://github.com/acme/app/pull/#{number}",
        "mergedAt" => "2026-01-01T00:00:00Z",
        "updatedAt" => updated,
        "author" => user("alice"),
        "comments" => %{"nodes" => []},
        "reviews" => %{"nodes" => []}
      },
      extra
    )
  end

  # A repository that lists `prs` (kept latest update first) as GitHub does, with
  # cursors that are positions. Reports each request.
  defp serve(prs, page_size \\ 2) do
    parent = self()
    prs = Enum.sort_by(prs, & &1["updatedAt"], :desc)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      variables = Jason.decode!(body)["variables"]
      send(parent, {:request, variables})
      from = String.to_integer(variables["after"] || "0")
      next = from + page_size

      Req.Test.json(conn, %{
        "data" => %{
          "repository" => %{
            "items" => %{
              "nodes" => Enum.slice(prs, from, page_size),
              "pageInfo" => %{
                "hasNextPage" => next < length(prs),
                "endCursor" => Integer.to_string(next)
              }
            }
          }
        }
      })
    end)
  end

  defp fail(errors),
    do: Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"errors" => errors}))

  defp requests(acc \\ []) do
    receive do
      {:request, variables} -> requests([variables["after"] | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp sync(source), do: perform_job(PullRequestSync, %{"source_id" => source.id})

  defp staged(source),
    do: Repo.all(from p in PendingChunk, where: p.source_id == ^source.id, order_by: p.id)

  # The numbers staged since the last call.
  defp take_staged(source) do
    rows = staged(source)
    PendingChunks.delete_by_ids(Enum.map(rows, & &1.id))
    Enum.map(rows, & &1.metadata["pr"])
  end

  defp cursor(source), do: SyncCursor.get(source.id, "pull_requests")

  defp chunks(source), do: Repo.all(from c in Chunk, where: c.source_id == ^source.id)

  defp index!(source), do: for(row <- staged(source), do: {:ok, _} = FileIngest.apply(row, []))

  defp stage!(source, path) do
    {:ok, _} =
      PendingChunks.insert_raw_all([
        %{
          source: "git",
          source_id: source.id,
          source_type: "git_repo",
          natural_key: "repo:#{source.id}:#{path}",
          lang: "markdown",
          content_hash: "h",
          raw_content: "text",
          metadata: %{"path" => path, "name" => "PR"}
        }
      ])
  end

  test "stages every merged pull request, across pages", %{source: source} do
    serve(for n <- 1..5, do: pr(n, "2026-02-0#{n}T00:00:00Z"))
    assert :ok = sync(source)

    assert requests() == [nil, "2", "4"]
    assert [%{metadata: %{"pr" => 5}} | _] = rows = staged(source)
    assert length(rows) == 5

    row = List.last(rows)

    assert row.raw_content =~
             "# Change 1\n\nPull request #1 in acme/app by @alice, merged 2026-01-01"

    assert row.raw_content =~ "Why 1."

    assert row.metadata == %{
             "path" => ".git/pulls/1",
             "name" => "PR #1",
             "pr" => 1,
             "url" => "https://github.com/acme/app/pull/1",
             "state" => "merged",
             "merged_at" => "2026-01-01T00:00:00Z",
             "author" => "alice",
             "reviewers" => []
           }

    assert cursor(source) == %{"watermark" => "2026-02-05T00:00:00Z"}
  end

  test "the next sync stages what was updated since, and stops there", %{source: source} do
    prs = for n <- 1..6, do: pr(n, "2026-02-0#{n}T00:00:00Z")
    serve(prs)
    assert :ok = sync(source)
    take_staged(source)
    requests()

    serve(List.replace_at(prs, 0, pr(1, "2026-02-07T00:00:00Z")))
    assert :ok = sync(source)
    # 6 is as old as the watermark: read again, the owner skips it.
    assert take_staged(source) == [1, 6]
    assert requests() == [nil, "2"]
    assert cursor(source) == %{"watermark" => "2026-02-07T00:00:00Z"}
  end

  test "no update is missed: same times, and updates while a pass runs", %{source: source} do
    same = "2026-02-01T00:00:00Z"
    prs = for n <- 1..50, do: pr(n, same)
    serve(prs)

    # A run is bounded; the next one continues.
    assert {:snooze, _} = sync(source)
    assert length(take_staged(source)) == 40
    assert %{"pass" => %{"after" => "40", "newest" => ^same}} = cursor(source)

    # One already staged is updated now, and moves to the front.
    serve(List.replace_at(prs, 0, pr(1, "2026-02-02T00:00:00Z")))
    assert :ok = sync(source)
    assert length(take_staged(source)) == 10
    assert cursor(source) == %{"watermark" => same}

    assert {:snooze, _} = sync(source)
    assert :ok = sync(source)
    assert 1 in take_staged(source)
    assert cursor(source) == %{"watermark" => "2026-02-02T00:00:00Z"}
  end

  test "a failed page loses nothing, and a dead cursor starts the pass over", %{source: source} do
    serve(for n <- 1..50, do: pr(n, "2026-02-01T00:00:00Z"))
    assert {:snooze, _} = sync(source)
    before = cursor(source)

    fail([%{"message" => "Something broke"}])
    assert {:error, {:github, "Something broke"}} = sync(source)
    assert cursor(source) == before

    fail([%{"type" => "RATE_LIMITED", "message" => "rate limit"}])
    assert {:snooze, 60} = sync(source)
    assert cursor(source) == before

    fail([%{"message" => "`40` does not appear to be a valid cursor."}])
    assert {:error, :invalid_cursor} = sync(source)
    assert cursor(source) == %{"pass" => %{}}
  end

  test "a later pass whose cursor died goes back to where it began", %{source: source} do
    begun = %{"until" => "2026-02-01T00:00:00Z", "force" => true}
    page = Map.merge(begun, %{"after" => "2", "newest" => "2026-02-09T00:00:00Z"})
    cursor = %{"watermark" => "2026-02-01T00:05:00Z", "pass" => page}
    SyncCursor.put!(source.id, %{"pull_requests" => cursor})

    # GitHub hands back the cursor it was given.
    info = %{"hasNextPage" => true, "endCursor" => "2"}
    answer = %{"repository" => %{"items" => %{"nodes" => [], "pageInfo" => info}}}
    Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"data" => answer}))

    assert {:error, :invalid_cursor} = sync(source)
    assert cursor(source) == %{cursor | "pass" => begun}
  end

  test "a pass starts a little before the watermark", %{source: source} do
    SyncCursor.put!(source.id, %{"pull_requests" => %{"watermark" => "2026-02-01T00:10:00Z"}})
    times = [{1, "00:04:59"}, {2, "00:05:00"}, {3, "00:10:00"}]
    serve(for {n, time} <- times, do: pr(n, "2026-02-01T#{time}Z"))
    assert :ok = sync(source)
    assert take_staged(source) == [3, 2]
  end

  test "a page GitHub gives up on is asked for again, smaller", %{source: source} do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case Jason.decode!(body)["variables"] do
        %{"first" => 25} ->
          Plug.Conn.send_resp(conn, 502, "")

        %{"first" => 5} ->
          info = %{"hasNextPage" => false, "endCursor" => nil}
          nodes = [pr(1, "2026-02-01T00:00:00Z")]
          answer = %{"repository" => %{"items" => %{"nodes" => nodes, "pageInfo" => info}}}
          Req.Test.json(conn, %{"data" => answer})
      end
    end)

    assert :ok = sync(source)
    assert take_staged(source) == [1]

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      variables = Jason.decode!(body)["variables"]
      send(parent, {:size, variables["first"], variables["comments"]})
      Plug.Conn.send_resp(conn, 504, "")
    end)

    assert {:error, :too_costly} = sync(source)

    for {first, comments} <- [{25, 100}, {5, 100}, {1, 100}, {1, 10}],
        do: assert_received({:size, ^first, ^comments})

    refute_received {:size, _, _}
  end

  test "renders what people said; leaves out bots, hidden and unsubmitted text", %{source: source} do
    comment = &Map.merge(%{"body" => &1, "author" => user("bob")}, &2)
    review = &%{"body" => &1, "state" => &2, "author" => &3}

    serve([
      pr(1, "2026-02-01T00:00:00Z", %{
        "body" => "## Why\r\n\r\nBecause.",
        "comments" => %{
          "nodes" => [
            comment.("Looks good", %{}),
            comment.("Coverage 98%", %{"author" => user("codecov", "Bot")}),
            comment.("AI says", %{"author" => user("CodeRabbitAI")}),
            comment.("Spam", %{"isMinimized" => true}),
            comment.("From a deleted account", %{"author" => nil})
          ]
        },
        "reviews" => %{
          "nodes" => [
            review.("Rename this", "CHANGES_REQUESTED", user("carol")),
            review.("", "APPROVED", user("carol")),
            review.("", "APPROVED", user("dan")),
            review.("My draft", "PENDING", user("erin")),
            review.("I replied", "COMMENTED", user("alice"))
          ]
        }
      })
    ])

    assert :ok = sync(source)
    assert [%{raw_content: text, metadata: metadata}] = staged(source)

    assert text =~ "## Why\n\nBecause.\n\n## Comments\n\n**@bob:** Looks good\n\n**@ghost:** From"
    assert text =~ "## Reviews\n\n**@carol (changes requested):** Rename this\n\n**@alice"
    for left_out <- ~w(Coverage AI Spam draft dan), do: refute(text =~ left_out)
    assert metadata["reviewers"] == ["carol", "dan"]
  end

  test "an approval without a comment changes the document", %{source: source} do
    serve([pr(1, "2026-02-01T00:00:00Z")])
    assert :ok = sync(source)
    approval = %{"body" => "", "state" => "APPROVED", "author" => user("bob")}
    serve([pr(1, "2026-02-01T00:00:00Z", %{"reviews" => %{"nodes" => [approval]}})])
    assert :ok = sync(source)

    assert [before, later] = staged(source)
    assert before.raw_content == later.raw_content
    assert before.content_hash != later.content_hash
  end

  test "no amount or kind of comment keeps a pull request out of the index", %{source: source} do
    comments = for n <- 1..40, do: %{"body" => "#{n} " <> String.duplicate("word ", 13_000)}
    review = %{"body" => "Ship it", "state" => "APPROVED", "author" => user("carol")}

    serve([
      pr(1, "2026-02-01T00:00:00Z", %{
        "body" => "Why\0 not.",
        "comments" => %{"nodes" => comments ++ [%{"body" => "The last one"}]},
        "reviews" => %{"nodes" => [review]}
      })
    ])

    assert :ok = sync(source)
    assert [%{status: "raw", raw_content: text}] = staged(source)
    assert byte_size(text) in 190_000..263_000
    for kept <- ["Why not.", "1 word", "The last one", "Ship it"], do: assert(text =~ kept)
  end

  test "only a path under .git is virtual" do
    refute GitHubDocs.virtual?("pulls/1")
    refute GitHubDocs.virtual?(".github/pulls/1")
    refute GitHubDocs.virtual?(nil)
    assert GitHubDocs.virtual?(GitHubDocs.path("pulls", 1))
  end

  # gitleaks, when it works, misses a plain password in prose: the other scan must
  # run too. CI has no gitleaks, and would pass without it.
  defp gitleaks_finding_nothing! do
    prev = Application.get_env(:retrieval_node, :gitleaks_cmd)
    Application.put_env(:retrieval_node, :gitleaks_cmd, "true")
    on_exit(fn -> Application.put_env(:retrieval_node, :gitleaks_cmd, prev) end)
  end

  test "nothing of a secret in a title, a description or a comment is indexed", %{source: source} do
    gitleaks_finding_nothing!()
    key = "AKIA1234567890ABCDEF"

    serve([
      pr(1, "2026-02-01T00:00:00Z", %{
        "title" => "Use #{key}",
        "body" => "the password: hunter2hunter2",
        "comments" => %{"nodes" => [%{"body" => "no, #{key}", "author" => user("bob")}]}
      })
    ])

    assert :ok = sync(source)
    index!(source)

    assert [_ | _] = chunks = chunks(source)
    assert Enum.any?(chunks, &(&1.context_breadcrumb =~ "PR #1"))
    everything = inspect(chunks, limit: :infinity, printable_limit: :infinity)
    refute everything =~ key
    refute everything =~ "hunter2"
  end

  describe "the option" do
    test "turned off, removes the pull requests and only those", %{source: source} do
      for path <- [".git/pulls/1", "README.md", "pulls/1"], do: stage!(source, path)
      index!(source)
      stage!(source, ".git/pulls/2")
      SyncCursor.put!(source.id, %{"last_sha" => "abc", "pull_requests" => %{"watermark" => "x"}})
      source |> Ecto.Changeset.change(config: %{}) |> Repo.update!()

      # No stub: GitHub is not asked.
      assert :ok = sync(source)

      deleted = for %{status: "deleted"} = row <- staged(source), do: row.metadata["path"]
      assert Enum.sort(deleted) == [".git/pulls/1", ".git/pulls/2"]
      assert SyncCursor.state!(source.id).cursor == %{"last_sha" => "abc"}
    end

    test "decides which sources cron, a manual sync and a re-chunk take", %{source: on} do
      off = source!("off", %{})
      leftover = source!("leftover", %{})
      SyncCursor.put!(leftover.id, %{"pull_requests" => %{"watermark" => nil}})
      inactive = source!("inactive", @on)
      inactive |> Ecto.Changeset.change(active: false) |> Repo.update!()

      queued = fn ->
        ids = for job <- all_enqueued(worker: PullRequestSync), do: job.args["source_id"]
        Repo.delete_all(Oban.Job)
        Enum.sort(ids)
      end

      expected = Enum.sort([on.id, leftover.id])

      assert :ok = perform_job(SyncScheduler, %{"kind" => "git_prs"})
      assert queued.() == expected

      for source <- [on, off, leftover], do: {:ok, %{}} = Inventory.enqueue_sync(source)
      assert_enqueued(worker: RepoSync, args: %{"source_id" => off.id})
      assert queued.() == expected

      assert {:ok, %{enqueued: 5}} = Rechunk.run()
      assert queued.() == expected
    end
  end

  test "a re-chunk stages everything again with force, and resumes", %{source: source} do
    serve(for n <- 1..50, do: pr(n, "2026-02-01T00:00:00Z"))
    SyncCursor.put!(source.id, %{"pull_requests" => %{"watermark" => "2026-03-01T00:00:00Z"}})

    {:ok, job} =
      Oban.insert(PullRequestSync.new(%{"source_id" => source.id, "rechunk" => true}))

    assert {:snooze, _} = PullRequestSync.perform(job)
    assert Repo.reload!(job).args == %{"source_id" => source.id}
    assert :ok = sync(source)

    rows = staged(source)
    assert rows |> Enum.map(& &1.metadata["pr"]) |> Enum.uniq() |> length() == 50
    assert Enum.all?(rows, & &1.force)

    # Done: a plain sync again.
    assert {:snooze, _} = sync(source)
    refute Enum.any?(staged(source) -- rows, & &1.force)
  end

  test "stops with a reason when it can't work", %{source: source} do
    fail([%{"type" => "NOT_FOUND", "message" => "Could not resolve to a Repository"}])

    log =
      capture_log(fn -> assert {:error, {:github_access, "Could not" <> _}} = sync(source) end)

    assert log =~ "source=app pull requests not synced: Could not resolve"

    Application.put_env(:retrieval_node, :github, [])
    log = capture_log(fn -> assert {:cancel, {:not_configured, _}} = sync(source) end)
    assert log =~ "set GITHUB_TOKEN"

    source |> Ecto.Changeset.change(identifier: "file:///srv/app") |> Repo.update!()
    assert {:cancel, :not_on_github} = sync(source)
    source |> Ecto.Changeset.change(active: false) |> Repo.update!()
    assert {:cancel, :ineligible} = sync(source)
  end

  test "a run ends before Lifeline would start a second one" do
    assert PullRequestSync.timeout(%Oban.Job{}) < :timer.minutes(20)
  end
end
