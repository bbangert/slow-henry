defmodule RetrievalNode.Ingest.Workers.PullRequestSyncTest do
  # async: false — application env (token, Req.Test plug), and owner processes
  # that share the SQL sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.GitHub.Cooldown
  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, PendingChunks, Rechunk, SyncCursor}
  alias RetrievalNode.Ingest.Workers.{PullRequestSync, RepoSync, SyncScheduler}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @on %{"pull_requests" => true}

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

  defp user(login, type \\ "User"), do: %{"login" => login, "__typename" => type}

  defp pr(number, updated, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "PR_#{number}",
        "number" => number,
        "title" => "Change #{number}",
        "body" => "Why #{number}.",
        "url" => "https://github.com/acme/app/pull/#{number}",
        "state" => "MERGED",
        "isDraft" => false,
        "createdAt" => "2025-12-31T00:00:00Z",
        "mergedAt" => "2026-01-01T00:00:00Z",
        "updatedAt" => updated,
        "author" => user("alice"),
        "comments" => %{"nodes" => []},
        "reviews" => %{"nodes" => []}
      },
      extra
    )
  end

  # Answers a request by its variables: those of a listing, or of a read (`ids`).
  defp github(fun) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"query" => query, "variables" => variables} = Jason.decode!(body)
      assert variables["ids"] || query =~ "pullRequests(states: $states,"
      fun.(conn, variables)
    end)
  end

  defp list(conn, prs, next) do
    info = %{"hasNextPage" => next != nil, "endCursor" => next}
    fields = ~w(id number state updatedAt mergedAt author)
    items = %{"nodes" => Enum.map(prs, &Map.take(&1, fields)), "pageInfo" => info}
    Req.Test.json(conn, %{"data" => %{"repository" => %{"items" => items}}})
  end

  defp read(conn, prs), do: Req.Test.json(conn, %{"data" => %{"nodes" => prs}})

  # A repository that lists `prs` as GitHub does, by update or by creation (their
  # number), with cursors that are positions. Reports each request.
  defp serve(prs, page_size \\ 2) do
    parent = self()

    github(fn
      conn, %{"ids" => ids} ->
        send(parent, {:read, ids})
        read(conn, for(id <- ids, do: Enum.find(prs, &(&1["id"] == id))))

      conn, variables ->
        send(parent, {:request, variables})

        prs = Enum.filter(prs, &(&1["state"] in variables["states"]))

        prs =
          case Map.values(variables["order"]) do
            ["DESC", "UPDATED_AT"] -> Enum.sort_by(prs, & &1["updatedAt"], :desc)
            ["ASC", "CREATED_AT"] -> Enum.sort_by(prs, & &1["number"])
          end

        from = String.to_integer(variables["after"] || "0")
        next = from + page_size
        next = if next < length(prs), do: Integer.to_string(next)
        list(conn, Enum.slice(prs, from, page_size), next)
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

  # No name, as a file staged before this existed.
  defp stage!(source, path) do
    row = GitHubDocs.row(source, "pulls", 1, "text", %{"name" => "PR"})
    key = "repo:#{source.id}:#{path}"
    row = %{row | natural_key: key, metadata: %{"path" => path}}
    {:ok, _} = PendingChunks.insert_raw_all([row])
  end

  test "stages every merged pull request, across pages", %{source: source} do
    serve(for n <- 1..5, do: pr(n, "2026-02-0#{n}T00:00:00Z"))
    assert :ok = sync(source)

    assert requests() == [nil, "2", "4"]
    assert [%{metadata: %{"pr" => 5}}, _, _, _, row] = staged(source)
    header = "# Change 1\n\nPull request #1 in acme/app by @alice, merged 2026-01-01"
    assert row.raw_content == header <> "\n\nWhy 1.\n"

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
    prs = for n <- 1..130, do: pr(n, same)
    serve(prs)

    # A run is bounded, below Lifeline's 20 minutes; the next one continues.
    assert PullRequestSync.timeout(%Oban.Job{}) < :timer.minutes(20)
    assert {:snooze, _} = sync(source)
    assert length(take_staged(source)) == 120
    assert %{"pass" => %{"after" => "120", "newest" => ^same}} = cursor(source)

    # The last one, not staged yet, is updated now and moves to the front.
    serve(List.replace_at(prs, 129, pr(130, "2026-02-02T00:00:00Z")))
    assert :ok = sync(source)
    rest = take_staged(source)
    assert length(rest) == 10
    refute 130 in rest
    assert cursor(source) == %{"watermark" => same}

    assert {:snooze, _} = sync(source)
    assert 130 in take_staged(source)
    assert :ok = sync(source)
    assert cursor(source) == %{"watermark" => "2026-02-02T00:00:00Z"}
  end

  test "a failed page loses nothing, and a dead cursor starts the pass over", %{source: source} do
    serve(for n <- 1..130, do: pr(n, "2026-02-01T00:00:00Z"))
    assert {:snooze, _} = sync(source)
    before = cursor(source)

    fail([%{"message" => "Something broke"}])
    assert {:error, {:github, "Something broke"}} = sync(source)
    assert cursor(source) == before

    fail([%{"type" => "RATE_LIMITED", "message" => "rate limit"}])
    assert {:error, :rate_limited} = sync(source)
    assert cursor(source) == before
    Cooldown.clear()

    fail([%{"message" => "`120` does not appear to be a valid cursor."}])
    assert {:error, :invalid_cursor} = sync(source)
    assert cursor(source) == %{"pass" => %{}}

    waits = for n <- 1..4, do: PullRequestSync.backoff(%Oban.Job{attempt: n})
    assert waits == [60, 120, 240, 480]
  end

  test "a later pass whose cursor died goes back to where it began", %{source: source} do
    begun = %{"until" => "2026-02-01T00:00:00Z"}
    page = Map.merge(begun, %{"after" => "2", "newest" => "2026-02-09T00:00:00Z"})
    cursor = %{"watermark" => "2026-02-01T00:05:00Z", "pass" => page}
    SyncCursor.put!(source.id, %{"pull_requests" => cursor})

    # GitHub hands back the cursor it was given.
    github(fn conn, _variables -> list(conn, [], "2") end)
    assert {:error, :invalid_cursor} = sync(source)
    assert cursor(source) == %{cursor | "pass" => begun}
  end

  test "a pass starts a little before the watermark", %{source: source} do
    SyncCursor.put!(source.id, %{"pull_requests" => %{"watermark" => "2026-02-01T00:10:00Z"}})
    times = [{1, "00:04:59"}, {2, "00:05:00"}, {3, "00:10:00"}]
    serve(for({n, time} <- times, do: pr(n, "2026-02-01T#{time}Z")), 25)
    assert :ok = sync(source)
    assert take_staged(source) == [3, 2]
    # Only those are read.
    assert_received {:read, ["PR_3", "PR_2"]}
    refute_received {:read, _}
  end

  test "what GitHub gives up on is asked for again, smaller, and never skipped",
       %{source: source} do
    parent = self()
    prs = for n <- 7..1//-1, do: pr(n, "2026-02-0#{n}T00:00:00Z")

    # Number 2 is the slow one.
    slow = fn slow? ->
      github(fn
        conn, %{"ids" => ids} = variables ->
          send(parent, {:size, length(ids), variables["comments"]})

          if slow?.(ids),
            do: Plug.Conn.send_resp(conn, 504, ""),
            else: read(conn, for(pr <- prs, pr["id"] in ids, do: pr))

        conn, _variables ->
          list(conn, prs, nil)
      end)
    end

    slow.(&("PR_2" in &1))
    assert {:error, :too_costly} = sync(source)
    for size <- [{7, 100}, {1, 100}, {1, 10}], do: assert_size(size)
    assert staged(source) == []
    assert cursor(source) == nil

    # One that GitHub leaves out of its answer is not skipped either.
    github(fn
      conn, %{"ids" => _} -> read(conn, [nil | tl(prs)])
      conn, _variables -> list(conn, prs, nil)
    end)

    assert {:error, :item_missing} = sync(source)
    assert cursor(source) == nil

    slow.(&("PR_2" in &1 and length(&1) > 1))
    assert :ok = sync(source)
    assert take_staged(source) == Enum.to_list(7..1//-1)
  end

  defp assert_size({count, comments}), do: assert_received({:size, ^count, ^comments})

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
    assert byte_size(text) in 190_000..(256 * 1024)
    for kept <- ["Why not.", "1 word", "The last one", "Ship it"], do: assert(text =~ kept)
  end

  # Both scans must run. This gitleaks knows one secret the regexes don't, and misses
  # a plain password, as the real one does in prose. CI has none at all.
  defp stub_gitleaks!(secret) do
    path = Path.join(System.tmp_dir!(), "gitleaks-#{System.unique_integer([:positive])}")
    prev = Application.get_env(:retrieval_node, :gitleaks_cmd)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :gitleaks_cmd, prev)
      File.rm(path)
    end)

    File.write!(path, """
    #!/bin/sh
    grep -qF '#{secret}' "$4" || exit 0
    echo '[{"RuleID":"stub","Secret":"#{secret}"}]' > "$8"
    exit 1
    """)

    File.chmod!(path, 0o700)
    Application.put_env(:retrieval_node, :gitleaks_cmd, path)
  end

  test "nothing of a secret in a title, a description or a comment is indexed", %{source: source} do
    stub_gitleaks!("glx_only-gitleaks")
    key = "AKIA1234567890ABCDEF"

    serve([
      pr(1, "2026-02-01T00:00:00Z", %{
        "title" => "Use #{key}",
        "body" => "the password: hunter2hunter2, and glx_only-gitleaks",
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
    refute everything =~ "glx_only"
  end

  describe "the option" do
    test "turned off, removes the pull requests and only those", %{source: source} do
      for path <- [".git/pulls/1", "README.md", "pulls/1"], do: stage!(source, path)
      index!(source)
      stage!(source, ".git/pulls/2")
      SyncCursor.put!(source.id, %{"last_sha" => "abc", "pull_requests" => %{"watermark" => "x"}})
      source = source |> Ecto.Changeset.change(config: %{}) |> Repo.update!()

      # Not when the rate limit its sync waits for is over, but now.
      cron = fn -> perform_job(SyncScheduler, %{"kind" => "git_prs"}) end

      for enqueue <- [cron, fn -> Inventory.enqueue_sync(source) end] do
        job = Oban.insert!(PullRequestSync.new(%{"source_id" => source.id}, schedule_in: 9999))
        enqueue.()
        assert DateTime.diff(Repo.reload!(job).scheduled_at, DateTime.utc_now()) <= 0
        Repo.delete!(job)
      end

      # No stub: GitHub is not asked.
      assert :ok = sync(source)

      deleted =
        for %{status: "deleted", force: true} = p <- staged(source), do: p.metadata["path"]

      assert Enum.sort(deleted) == [".git/pulls/1", ".git/pulls/2"]

      # Still due until the owner has applied them, in case it gives up on one.
      assert SyncCursor.state!(source.id).cursor == %{"last_sha" => "abc", "pull_requests" => %{}}
      index!(source)
      PendingChunks.delete_by_ids(Enum.map(staged(source), & &1.id))
      assert :ok = sync(source)
      assert staged(source) == []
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

  describe "open pull requests" do
    @open Map.put(@on, "open_pull_requests", true)
    @bots Map.put(@open, "bot_pull_requests", true)

    defp configure!(source, config),
      do: source |> Repo.reload!() |> Ecto.Changeset.change(config: config) |> Repo.update!()

    defp open(number, updated, extra \\ %{}),
      do: pr(number, updated, Map.merge(%{"state" => "OPEN", "mergedAt" => nil}, extra))

    # What the last sync staged, now applied: each number and what came of it.
    defp changes(source) do
      for row <- staged(source) do
        same? = FileIngest.apply(row, []) == {:skipped, :unchanged}
        PendingChunks.delete_by_ids([row.id])
        {Path.basename(row.metadata["path"]), if(same?, do: "same", else: row.status)}
      end
    end

    test "come and go with the options that let them in", %{source: source} do
      by_bot = %{"author" => user("dependabot", "Bot")}

      serve([
        pr(1, "2026-02-01T00:00:00Z", by_bot),
        open(2, "2026-02-02T00:00:00Z"),
        open(3, "2026-02-03T00:00:00Z", by_bot),
        pr(4, "2026-02-04T00:00:00Z", %{"state" => "CLOSED", "mergedAt" => nil})
      ])

      steps = [
        {@on, [{"1", "raw"}]},
        # More is let in: everything is read again, also what the watermark is past.
        {@open, [{"2", "raw"}, {"1", "same"}]},
        {@bots, [{"3", "raw"}, {"2", "same"}, {"1", "same"}]},
        # Less: only the overlap with the watermark is.
        {@open, [{"3", "deleted"}]},
        {@on, [{"2", "deleted"}]}
      ]

      for {config, expected} <- steps do
        source = configure!(source, config)
        assert :ok = sync(source)
        assert changes(source) == expected

        assert cursor(source)["scope"] ==
                 if(config != @on, do: Map.delete(config, "pull_requests"))

        assert :ok = sync(source)
        refute Enum.any?(changes(source), &match?({_, "deleted"}, &1))
      end
    end

    test "say so, and how old they are", %{source: source} do
      source = configure!(source, @bots)
      bot = %{"isDraft" => true, "author" => user("renovate", "Bot")}
      serve([open(1, "2026-02-01T00:00:00Z"), open(2, "2026-02-02T00:00:00Z", bot)])
      assert :ok = sync(source)
      assert [draft, ready] = staged(source)

      assert draft.raw_content =~ "by @renovate, draft, opened 2025-12-31\n"
      assert ready.raw_content =~ "by @alice, opened 2025-12-31, not merged\n"
      assert %{"draft" => true, "bot" => true, "name" => "PR #2 [open]"} = draft.metadata
      assert %{"state" => "open", "updated_at" => "2026-02-01T00:00:00Z"} = ready.metadata
      for key <- ~w(draft bot merged_at), do: refute(is_map_key(ready.metadata, key))
    end

    test "are replaced when merged, removed when closed", %{source: source} do
      source = configure!(source, @open)
      serve(for n <- 1..2, do: open(n, "2026-02-01T00:00:00Z"))
      assert :ok = sync(source)
      assert changes(source) == [{"1", "raw"}, {"2", "raw"}]

      closed = &pr(&1, "2026-02-03T00:00:00Z", %{"state" => "CLOSED", "mergedAt" => nil})
      # 3 was never indexed.
      serve([pr(1, "2026-02-02T00:00:00Z"), closed.(2), closed.(3)])
      assert :ok = sync(source)
      assert changes(source) == [{"2", "deleted"}, {"1", "raw"}]
      assert [%{metadata: %{"state" => "merged", "name" => "PR #1"}}] = chunks(source)
    end

    test "turned off, one staged as merged stays, though indexed as open", %{source: source} do
      source = configure!(source, @open)
      serve([open(1, "2026-02-01T00:00:00Z")])
      assert :ok = sync(source)
      changes(source)
      serve([pr(1, "2026-02-02T00:00:00Z")])
      assert :ok = sync(source)
      source = configure!(source, @on)
      assert :ok = sync(source)
      assert [%{status: "raw"} | _] = staged(source)
      refute Enum.any?(staged(source), &(&1.status == "deleted"))

      # Unless the owner gave up on it: then it is the open one that is searchable.
      Repo.update_all(PendingChunk, set: [raw_content: nil])
      assert :ok = sync(source)
      assert Enum.any?(staged(source), &(&1.status == "deleted"))
    end

    test "closed between being listed and being read, it waits for the next pass",
         %{source: source} do
      source = configure!(source, @open)
      listed = open(1, "2026-02-01T00:00:00Z")
      serve([listed])
      assert :ok = sync(source)
      assert changes(source) == [{"1", "raw"}]
      closed = open(1, "2026-02-02T00:00:00Z", %{"state" => "CLOSED"})

      github(fn
        conn, %{"ids" => _} -> read(conn, [closed])
        conn, _variables -> list(conn, [listed], nil)
      end)

      assert :ok = sync(source)
      assert staged(source) == []
      serve([closed])
      assert :ok = sync(source)
      assert changes(source) == [{"1", "deleted"}]
    end
  end

  describe "max_age" do
    defp ago(days), do: "#{Date.add(Date.utc_today(), -days)}T12:00:00Z"

    defp merged(number, updated, merged),
      do: pr(number, ago(updated), %{"mergedAt" => ago(merged)})

    test "leaves out and removes what is older, and reads no further", %{source: source} do
      prs = [
        open(1, ago(1)),
        # Commented on lately, but merged long ago.
        merged(2, 2, 400),
        merged(3, 3, 20),
        open(4, ago(40)),
        merged(5, 50, 50),
        merged(6, 60, 60)
      ]

      serve(prs)
      aged = &Map.put(@open, "max_age", &1)
      source = configure!(source, aged.("30d"))
      assert :ok = sync(source)
      assert changes(source) == [{"1", "raw"}, {"3", "raw"}]
      assert requests() == [nil, "2"]
      assert_received {:read, ["PR_1"]}

      # Longer, then none: older ones are read.
      source = configure!(source, aged.("8w"))
      assert :ok = sync(source)
      assert changes(source) == [{"1", "same"}, {"3", "same"}, {"4", "raw"}, {"5", "raw"}]
      source = configure!(source, @open)
      assert :ok = sync(source)
      assert for({n, "raw"} <- changes(source), do: n) == ~w(2 6)

      # Shorter: by the date of the merge or, when open, of the last update.
      source = configure!(source, aged.("30d"))
      requests()
      assert :ok = sync(source)
      deleted = for {n, "deleted"} <- changes(source), do: n
      assert Enum.sort(deleted) == ~w(2 4 5 6)
      assert requests() == [nil]
    end

    test "holds for a re-chunk too", %{source: source} do
      source = configure!(source, Map.put(@open, "max_age", "30d"))
      serve([open(1, ago(40)), merged(2, 1, 40), merged(3, 1, 1)])
      GitHubDocs.rechunk!(source, "pull_requests")
      assert :ok = sync(source)
      assert Enum.uniq(take_staged(source)) == [3]
    end
  end

  test "other options in the middle of a pass or a re-chunk start the listing over",
       %{source: source} do
    SyncCursor.put!(source.id, %{
      "pull_requests" => %{
        "scope" => %{"open_pull_requests" => true},
        "watermark" => "2026-02-01T00:00:00Z",
        "pass" => %{"until" => "2026-01-31T00:00:00Z", "after" => "7", "newest" => "x"},
        "rechunk" => %{"after" => "9"}
      }
    })

    # Less is let in: back to where the pass had to go, and no further.
    serve([pr(1, "2026-02-02T00:00:00Z"), pr(2, "2026-01-30T00:00:00Z")], 1)
    assert :ok = sync(source)
    assert requests() == [nil, "1", nil, "1"]
    assert take_staged(source) == [1, 2, 1]
    assert cursor(source) == %{"watermark" => "2026-02-02T00:00:00Z"}
  end

  test "a re-chunk stages everything again with force, whatever is updated meanwhile",
       %{source: source} do
    prs = for n <- 1..130, do: pr(n, "2026-02-01T00:00:00Z")
    serve(prs)
    watermark = %{"watermark" => "2026-03-01T00:00:00Z"}
    SyncCursor.put!(source.id, %{"pull_requests" => watermark})

    job = Oban.insert!(PullRequestSync.new(%{"source_id" => source.id, "rechunk" => true}))
    assert {:snooze, _} = PullRequestSync.perform(job)
    assert Repo.reload!(job).args == %{"source_id" => source.id}
    assert cursor(source) == Map.put(watermark, "rechunk", %{"after" => "120"})

    # An update that changes no text: the owner would skip it without force.
    serve(List.replace_at(prs, 129, pr(130, "2026-02-28T23:59:00Z")))
    assert :ok = sync(source)
    rows = staged(source)
    assert for(row <- rows, row.force, do: row.metadata["pr"]) == Enum.to_list(1..130)
    assert for(row <- rows, not row.force, do: row.metadata["pr"]) == [130]
    assert %{"watermark" => _} = cursor = cursor(source)
    assert map_size(cursor) == 1
  end

  test "a discussion too costly to fetch at once is fetched in parts", %{source: source} do
    comments = for n <- 1..120, do: %{"body" => "comment #{n}.", "author" => user("bob")}
    approve = &%{"body" => "", "state" => "APPROVED", "author" => user("rev#{&1}")}
    reviews = for n <- 1..60, do: approve.(n)

    part = fn items, size, cursor ->
      from = String.to_integer(cursor || "0")
      nodes = Enum.slice(items, from, size)
      to = from + length(nodes)
      info = %{"hasNextPage" => to < length(items), "endCursor" => if(nodes != [], do: "#{to}")}
      %{"nodes" => nodes, "pageInfo" => info}
    end

    github(fn
      conn, %{"ids" => _, "comments" => 100} ->
        Plug.Conn.send_resp(conn, 504, "")

      conn, %{"ids" => ["PR_1"]} = v ->
        # More than is indexed is never asked for.
        refute v["moreReviews"] != false and v["reviewsAfter"] == "50"

        discussion = %{
          "comments" => part.(comments, v["comments"], v["commentsAfter"]),
          "reviews" => part.(reviews, v["reviews"], v["reviewsAfter"])
        }

        left_out = if v["moreReviews"] == false, do: ["reviews"], else: []
        read(conn, [Map.drop(pr(1, "2026-02-01T00:00:00Z", discussion), left_out)])

      conn, _variables ->
        list(conn, [pr(1, "2026-02-01T00:00:00Z")], nil)
    end)

    assert :ok = sync(source)
    assert [%{raw_content: text, metadata: metadata}] = staged(source)
    # As much as in one request: the first 100.
    found = Regex.scan(~r/comment (\d+)\./, text, capture: :all_but_first)
    assert List.flatten(found) == Enum.map(1..100, &Integer.to_string/1)
    assert length(metadata["reviewers"]) == 50
  end

  test "a document fills its limit exactly, and never cuts the description", %{source: source} do
    limit = 256 * 1024
    review = &%{"body" => &1, "state" => "APPROVED", "author" => user("carol")}
    comment = &%{"body" => &1, "author" => user("bob")}

    size = fn n, body, last ->
      discussion = %{
        "body" => body,
        "reviews" => %{"nodes" => [review.("ok")]},
        "comments" => %{"nodes" => [comment.(last)]}
      }

      serve([pr(n, "2026-02-01T00:00:00Z", discussion)])
      SyncCursor.delete!(source.id, "pull_requests")
      assert :ok = sync(source)
      %{raw_content: text} = source |> staged() |> List.last()
      {byte_size(text), text =~ "## Comments"}
    end

    {base, true} = size.(1, "é", "x")
    assert size.(1, "é", String.duplicate("x", limit - base + 1)) == {limit, true}
    assert {_, false} = size.(1, "é", String.duplicate("x", limit - base + 2))

    assert {long, false} = size.(1, String.duplicate("€", 100_000), "x")
    assert long > 300_000
  end

  test "stops with a reason when it can't work", %{source: source} do
    fail([%{"type" => "NOT_FOUND", "message" => "Could not resolve to a Repository"}])

    log = capture_log(fn -> assert {:error, {:github_access, _}} = sync(source) end)
    assert log =~ "source=app pull requests not synced: Could not resolve"

    Application.put_env(:retrieval_node, :github, [])
    log = capture_log(fn -> assert {:cancel, {:not_configured, _}} = sync(source) end)
    assert log =~ "set GITHUB_TOKEN"

    source |> Ecto.Changeset.change(identifier: "file:///srv/app") |> Repo.update!()
    assert {:cancel, :not_on_github} = sync(source)
    source |> Ecto.Changeset.change(active: false) |> Repo.update!()
    assert {:cancel, :ineligible} = sync(source)
  end
end
