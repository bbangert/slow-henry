defmodule RetrievalNode.Ingest.RechunkTest do
  # async: false — application env (Req.Test plugs), and owner processes that
  # share the SQL sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias RetrievalNode.Ingest.{Rechunk, SourceOwner}
  alias RetrievalNode.Ingest.Workers.{DriveSync, JiraSync, RepoSync}
  alias RetrievalNode.Release
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source, SyncState}

  defp source(type, name, attrs \\ %{}) do
    Repo.insert!(struct(%Source{source_type: type, name: name, identifier: name}, attrs))
  end

  defp chunk(source, metadata) do
    Repo.insert!(%Chunk{
      source_id: source.id,
      source_type: source.source_type,
      chunk_key: "key-#{System.unique_integer([:positive])}",
      content_hash: "c",
      content: "old",
      context_breadcrumb: "crumb",
      metadata: metadata,
      file_hash: "file-hash"
    })
  end

  defp staged(source) do
    Repo.all(from p in PendingChunk, where: p.source_id == ^source.id, order_by: p.natural_key)
  end

  defp stub(key, fun) do
    prev = Application.fetch_env(:retrieval_node, key)
    Application.put_env(:retrieval_node, key, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      case prev do
        {:ok, value} -> Application.put_env(:retrieval_node, key, value)
        :error -> Application.delete_env(:retrieval_node, key)
      end
    end)

    Req.Test.stub(__MODULE__, fun)
  end

  # Runs a really inserted job (perform_job/2's has no id to update) and returns
  # its result and the args a re-run would get.
  defp run_job(worker, args) do
    {:ok, job} = Oban.insert(worker.new(args))
    result = worker.perform(job)
    {result, Repo.reload!(job).args}
  end

  defp staged_doc(source, doc_id, attrs) do
    Repo.insert!(
      struct(
        %PendingChunk{
          source: "drive",
          source_id: source.id,
          source_type: "drive_folder",
          natural_key: "drive:#{doc_id}",
          metadata: %{"doc_id" => doc_id}
        },
        attrs
      )
    )
  end

  describe "run/0" do
    test "enqueues a full or rechunking sync per syncable source, and writes no chunks" do
      git = source(:git_repo, "git")
      drive = source(:drive_folder, "drive")
      jira = source(:jira_project, "jira")
      off = source(:git_repo, "off", %{active: false})
      denied = source(:drive_folder, "denied", %{policy: :deny})
      indexed = chunk(git, %{"path" => "README.md"})

      assert {:ok, %{enqueued: 3, upgraded: 0, busy: []}} = Rechunk.run()

      assert_enqueued(worker: RepoSync, args: %{"source_id" => git.id, "full" => true})
      assert_enqueued(worker: DriveSync, args: %{"source_id" => drive.id, "rechunk" => true})
      assert_enqueued(worker: JiraSync, args: %{"source_id" => jira.id, "rechunk" => true})
      refute_enqueued(worker: RepoSync, args: %{"source_id" => off.id})
      refute_enqueued(worker: DriveSync, args: %{"source_id" => denied.id})
      assert Repo.reload!(indexed) == indexed
    end

    test "upgrades a sync still waiting, reports one already executing" do
      waiting = source(:drive_folder, "waiting")
      running = source(:git_repo, "running")
      {:ok, _} = Oban.insert(DriveSync.new(%{"source_id" => waiting.id}))
      {:ok, job} = Oban.insert(RepoSync.new(%{"source_id" => running.id}))
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])

      output = capture_io(fn -> assert :ok = Release.enqueue_rechunk() end)

      assert output =~ "0 sync(s) enqueued, 1 waiting sync(s) upgraded"
      assert output =~ "run again once it is done): running"
      assert_enqueued(worker: DriveSync, args: %{"source_id" => waiting.id, "rechunk" => true})
    end

    test "mix rn.rechunk takes no arguments" do
      assert Mix.Tasks.Rn.Rechunk.parse_args!([]) == :ok
      assert_raise Mix.Error, fn -> Mix.Tasks.Rn.Rechunk.parse_args!(["--all"]) end
    end
  end

  describe "DriveSync with rechunk" do
    setup do
      drive = source(:drive_folder, "drive")
      Repo.insert!(%SyncState{source_id: drive.id, cursor: %{"start_page_token" => "tok-0"}})
      chunk(drive, %{"doc_id" => "d1", "name" => "One"})
      chunk(drive, %{"doc_id" => "d1", "name" => "One"})
      chunk(drive, %{"doc_id" => "gone", "name" => "Gone"})
      %{drive: drive, args: %{"source_id" => drive.id, "rechunk" => true}}
    end

    # `exports` maps a document id to {status, body}; exporting any other raises.
    defp drive_stub(exports, changes \\ []) do
      stub(:drive_req_options, fn conn ->
        case Regex.run(~r{/files/([^/]+)/export\z}, conn.request_path) do
          [_, id] -> respond(conn, Map.fetch!(exports, id))
          nil -> Req.Test.json(conn, %{"newStartPageToken" => "tok-1", "changes" => changes})
        end
      end)
    end

    defp respond(conn, slow) when is_function(slow), do: respond(conn, slow.())

    defp respond(conn, {status, %{} = body}),
      do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

    defp respond(conn, {status, body}), do: Plug.Conn.send_resp(conn, status, body)

    defp cursor(drive),
      do: Repo.get_by!(SyncState, source_id: drive.id).cursor["start_page_token"]

    defp keys(source), do: source |> staged() |> Enum.map(& &1.natural_key)

    test "stages every held document again with force, then syncs", ctx do
      drive_stub(%{"d1" => {200, "# One"}, "gone" => {404, "not found"}})

      assert {:ok, args} = run_job(DriveSync, ctx.args)

      assert args == %{"source_id" => ctx.drive.id}
      assert [row] = staged(ctx.drive)
      assert %{natural_key: "drive:d1", force: true, lang: "markdown", status: "raw"} = row
      assert row.metadata == %{"doc_id" => "d1", "name" => "One"}
      assert cursor(ctx.drive) == "tok-1"
    end

    test "stages one batch per run, and syncs after the last", %{drive: drive} = ctx do
      for n <- 101..150, do: chunk(drive, %{"doc_id" => "c#{n}"})
      first = Map.new(101..150, &{"c#{&1}", {200, "# Doc"}})
      drive_stub(first)

      assert {{:snooze, 1}, args} = run_job(DriveSync, ctx.args)
      assert args == Map.put(ctx.args, "rechunk_from", "d1")
      assert length(staged(drive)) == 50
      assert cursor(drive) == "tok-0"

      # The first batch isn't stubbed any more, so exporting it again would raise.
      drive_stub(%{"d1" => {200, "# One"}, "gone" => {404, "not found"}})

      assert {:ok, args} = run_job(DriveSync, args)
      assert args == %{"source_id" => drive.id}
      assert length(staged(drive)) == 51
      assert cursor(drive) == "tok-1"
    end

    test "a document that fails to export is logged and skipped", %{drive: drive} = ctx do
      drive_stub(%{"d1" => {500, "boom"}, "gone" => {200, "# Back"}})

      log = capture_log(fn -> assert {:ok, _args} = run_job(DriveSync, ctx.args) end)

      assert log =~ "doc=d1 keeps its old chunks"
      assert keys(drive) == ["drive:gone"]
      assert cursor(drive) == "tok-1"
    end

    test "a batch in which nothing exports fails the job, to be retried", ctx do
      drive_stub(%{"d1" => {500, "boom"}, "gone" => {404, "not found"}})

      assert {{:error, :export_incomplete}, args} = run_job(DriveSync, ctx.args)

      assert args == Map.put(ctx.args, "rechunk_from", "")
      assert cursor(ctx.drive) == "tok-0"
    end

    test "a rate-limited export stops there, and the re-run resumes there", ctx do
      %{drive: drive} = ctx
      chunk(drive, %{"doc_id" => "a", "name" => "A"})

      for limit <- [
            {429, "slow down"},
            {403, %{"error" => %{"errors" => [%{"reason" => "userRateLimitExceeded"}]}}}
          ] do
        Repo.delete_all(PendingChunk)
        # "gone" sorts after "d1": the stub would raise if it were exported.
        drive_stub(%{"a" => {200, "# A"}, "d1" => limit})

        assert {{:snooze, 60}, args} = run_job(DriveSync, ctx.args)
        assert args == Map.put(ctx.args, "rechunk_from", "d1")
        assert keys(drive) == ["drive:a"]
        assert cursor(drive) == "tok-0"
        Repo.delete_all(Oban.Job)
      end

      drive_stub(%{"d1" => {200, "# One"}, "gone" => {404, "not found"}})

      assert {:ok, _args} = run_job(DriveSync, Map.put(ctx.args, "rechunk_from", "d1"))
      assert keys(drive) == ["drive:a", "drive:d1"]
    end

    test "a document that failed before a rate limit is logged when passed over", ctx do
      chunk(ctx.drive, %{"doc_id" => "a", "name" => "A"})
      limited = {429, "slow down"}
      drive_stub(%{"a" => {200, "# A"}, "d1" => {500, "boom"}, "gone" => limited})

      log =
        capture_log(fn ->
          assert {{:snooze, 60}, args} = run_job(DriveSync, ctx.args)
          assert args["rechunk_from"] == "gone"
        end)

      assert log =~ "doc=d1 keeps its old chunks"
    end

    test "a rate limit after nothing but failures stays where it was", ctx do
      drive_stub(%{"d1" => {500, "boom"}, "gone" => {429, "slow down"}})

      assert {{:snooze, 60}, args} = run_job(DriveSync, ctx.args)
      assert args == Map.put(ctx.args, "rechunk_from", "")
    end

    test "a 403 that isn't a rate limit is a failed export", ctx do
      forbidden = {403, %{"error" => %{"errors" => [%{"reason" => "forbidden"}]}}}
      drive_stub(%{"d1" => forbidden, "gone" => {200, "# Back"}})

      capture_log(fn -> assert {:ok, _args} = run_job(DriveSync, ctx.args) end)

      assert keys(ctx.drive) == ["drive:gone"]
    end

    test "a feed rate-limited after the re-chunk leaves a plain sync to run", ctx do
      stub(:drive_req_options, fn conn ->
        if conn.request_path =~ "export",
          do: Plug.Conn.send_resp(conn, 200, "# Doc"),
          else: Plug.Conn.send_resp(conn, 429, "slow down")
      end)

      assert {{:snooze, 60}, args} = run_job(DriveSync, ctx.args)
      assert args == %{"source_id" => ctx.drive.id}
    end

    test "a plain sync gets through a page over several rate limits", %{drive: drive} do
      changes = fn x_time ->
        for {id, time} <- [{"x", x_time}, {"y", "t1"}, {"z", "t1"}] do
          file = %{"id" => id, "name" => id, "mimeType" => "application/vnd.google-apps.document"}
          %{"fileId" => id, "time" => time, "file" => file}
        end
      end

      limited = {429, "slow down"}
      args = %{"source_id" => drive.id}

      # Each run stubs only what it may export: anything else raises.
      drive_stub(%{"x" => {200, "# X"}, "y" => limited}, changes.("t1"))
      assert {{:snooze, 60}, args} = run_job(DriveSync, args)
      drive_stub(%{"y" => {200, "# Y"}, "z" => limited}, changes.("t1"))
      assert {{:snooze, 60}, args} = run_job(DriveSync, args)

      assert args["exported"] == %{"x" => "t1", "y" => "t1"}
      assert keys(drive) == ["drive:x", "drive:y"]
      assert cursor(drive) == "tok-0"

      # "x" was edited in the meantime, so it is exported again.
      drive_stub(%{"x" => {200, "# X2"}, "z" => {200, "# Z"}}, changes.("t2"))
      assert {:ok, _args} = run_job(DriveSync, args)
      assert keys(drive) == ["drive:x", "drive:x", "drive:y", "drive:z"]
      assert cursor(drive) == "tok-1"
    end

    # With no time at all, each run still exports one document.
    defp no_time! do
      prev = Application.fetch_env!(:retrieval_node, :drive)
      on_exit(fn -> Application.put_env(:retrieval_node, :drive, prev) end)
      Application.put_env(:retrieval_node, :drive, [run_ms: 0] ++ prev)
    end

    test "a re-chunk out of time goes on where it stopped", %{drive: drive} = ctx do
      no_time!()
      # Exporting "gone" would raise.
      drive_stub(%{"d1" => {200, "# One"}})
      assert {{:snooze, 1}, args} = run_job(DriveSync, ctx.args)
      assert args == Map.put(ctx.args, "rechunk_from", "gone")
      assert keys(drive) == ["drive:d1"]

      # Out of time isn't a rate limit: with nothing exported, the job fails.
      drive_stub(%{"gone" => {500, "boom"}})
      assert {{:error, :export_incomplete}, ^args} = run_job(DriveSync, args)
    end

    test "a sync out of time goes on where it stopped", %{drive: drive} do
      no_time!()

      changes =
        for id <- ["x", "y"] do
          file = %{"id" => id, "name" => id, "mimeType" => "application/vnd.google-apps.document"}
          %{"fileId" => id, "time" => "t1", "file" => file}
        end

      drive_stub(%{"x" => {200, "# X"}}, changes)
      assert {{:snooze, 1}, args} = run_job(DriveSync, %{"source_id" => drive.id})
      assert args["exported"] == %{"x" => "t1"}
      assert cursor(drive) == "tok-0"

      drive_stub(%{"y" => {500, "boom"}}, changes)
      assert {{:error, :export_incomplete}, args} = run_job(DriveSync, args)

      drive_stub(%{"y" => {200, "# Y"}}, changes)
      assert {:ok, _args} = run_job(DriveSync, args)
      assert keys(drive) == ["drive:x", "drive:y"]
      assert cursor(drive) == "tok-1"
    end

    test "a sync out of time tries the rest before what failed", %{drive: drive} do
      no_time!()

      changes =
        for id <- ["bad", "x"] do
          file = %{"id" => id, "name" => id, "mimeType" => "application/vnd.google-apps.document"}
          %{"fileId" => id, "time" => "t1", "file" => file}
        end

      # Exporting "x" would raise, then "bad".
      drive_stub(%{"bad" => {500, "boom"}}, changes)
      assert {{:snooze, 1}, args} = run_job(DriveSync, %{"source_id" => drive.id})
      assert args["failed"] == %{"bad" => "t1"}

      # Only with all of the page tried does the job fail, and start over.
      drive_stub(%{"x" => {200, "# X"}}, changes)
      assert {{:error, :export_incomplete}, args} = run_job(DriveSync, args)
      assert %{"failed" => failed, "exported" => %{"x" => "t1"}} = args
      assert failed == %{}
      assert keys(drive) == ["drive:x"]
      assert cursor(drive) == "tok-0"

      drive_stub(%{"bad" => {200, "# Bad"}}, changes)
      assert {:ok, _args} = run_job(DriveSync, args)
      assert cursor(drive) == "tok-1"
    end

    test "a slow failure isn't an outage while there is time for another document", ctx do
      prev = Application.fetch_env!(:retrieval_node, :drive)
      on_exit(fn -> Application.put_env(:retrieval_node, :drive, prev) end)
      Application.put_env(:retrieval_node, :drive, [run_ms: 500] ++ prev)

      slow = fn ->
        Process.sleep(600)
        {500, "boom"}
      end

      drive_stub(%{"d1" => slow, "gone" => {200, "# Gone"}})
      {_outcome, args} = run_job(DriveSync, ctx.args)
      refute args["rechunk_from"] == ""
      assert keys(ctx.drive) == ["drive:gone"]
    end

    test "the newest staged row decides a document's name, or drops it", %{drive: drive} do
      for name <- ["Renamed", "Renamed again"] do
        staged_doc(drive, "d1", %{
          raw_content: "# x",
          content_hash: name,
          metadata: %{"doc_id" => "d1", "name" => name}
        })
      end

      staged_doc(drive, "gone", %{status: "deleted"})
      staged_doc(drive, "new", %{raw_content: "# new", content_hash: "n"})
      chunk(source(:drive_folder, "other"), %{"doc_id" => "elsewhere"})

      assert [%{doc_id: "d1", name: "Renamed again"}, %{doc_id: "new", name: nil}] =
               RetrievalNode.Ingest.drive_docs(drive.id, "", 9)
    end
  end

  describe "JiraSync with rechunk" do
    setup do
      jira = source(:jira_project, "jira", %{identifier: "P"})
      %{jira: jira, args: %{"source_id" => jira.id, "rechunk" => true}}
    end

    # Answers a key search with those keys (through `answer`), and the watermark
    # search with nothing. `status` picks the response's, from the JQL.
    defp jira_stub(status \\ fn _jql -> 200 end, answer \\ & &1) do
      test_pid = self()

      stub(:jira_req_options, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        jql = conn.query_params["jql"]
        send(test_pid, {:jql, jql, conn.query_params["validateQuery"]})

        keys = if jql =~ "key in", do: List.flatten(Regex.scan(~r/P-\d+/, jql)), else: []
        issues = for key <- answer.(keys), do: %{"key" => key, "fields" => %{"summary" => key}}

        case status.(jql) do
          200 -> Req.Test.json(conn, %{"issues" => issues})
          status -> Plug.Conn.send_resp(conn, status, "no")
        end
      end)
    end

    # Zero-padded, so key order is number order: 50 in the first batch.
    defp issues(jira), do: for(n <- 101..160, do: chunk(jira, %{"issue_key" => "P-#{n}"}))

    test "fetches the held issues a page per run, then syncs", %{jira: jira, args: args} do
      issues(jira)
      jira_stub()

      assert {{:snooze, 1}, next} = run_job(JiraSync, args)
      assert next == Map.put(args, "rechunk_from", "P-151")
      assert_received {:jql, "key in (\"P-101\"" <> _, "warn"}
      refute_received {:jql, _, _}

      assert {:ok, done} = run_job(JiraSync, next)
      assert done == %{"source_id" => jira.id}
      assert_received {:jql, "key in (\"P-151\"" <> _, "warn"}
      assert_received {:jql, "project = " <> _, nil}

      rows = staged(jira)
      assert length(rows) == 60
      assert Enum.all?(rows, &(&1.force and &1.lang == "text" and &1.status == "raw"))
    end

    test "a 429 or an error keeps the batch it stopped on", %{jira: jira, args: args} do
      issues(jira)
      args = Map.put(args, "rechunk_from", "P-151")

      jira_stub(fn _ -> 429 end)
      assert {{:snooze, 60}, ^args} = run_job(JiraSync, args)

      Repo.delete_all(Oban.Job)
      jira_stub(fn _ -> 500 end)
      assert {{:error, _}, ^args} = run_job(JiraSync, args)
      assert staged(jira) == []
    end

    test "a search failing after the last batch leaves a plain sync", %{jira: jira, args: args} do
      chunk(jira, %{"issue_key" => "P-1"})
      jira_stub(fn jql -> if jql =~ "key in", do: 200, else: 500 end)

      assert {{:error, _}, left} = run_job(JiraSync, args)
      assert left == %{"source_id" => jira.id}
      assert [%{natural_key: "jira:P-1"}] = staged(jira)
    end

    test "an issue answering under a new key isn't staged", %{jira: jira, args: args} do
      chunk(jira, %{"issue_key" => "P-1"})
      chunk(jira, %{"issue_key" => "P-2"})
      jira_stub(fn _ -> 200 end, &Enum.map(&1, fn key -> String.replace(key, "P-2", "P-900") end))

      log = capture_log(fn -> assert {:ok, _} = run_job(JiraSync, args) end)

      assert log =~ "didn't return (moved, deleted or hidden): P-2"
      assert [%{natural_key: "jira:P-1"}] = staged(jira)
    end

    test "issue keys are those indexed or staged for this source", %{jira: jira} do
      chunk(jira, %{"issue_key" => "P-2"})
      chunk(source(:jira_project, "other"), %{"issue_key" => "Q-1"})

      Repo.insert!(%PendingChunk{
        source: "jira",
        source_id: jira.id,
        source_type: "jira_project",
        natural_key: "jira:P-1",
        raw_content: "new",
        content_hash: "n",
        metadata: %{"issue_key" => "P-1"}
      })

      assert RetrievalNode.Ingest.issue_keys(jira.id, "", 9) == ["P-1", "P-2"]
      assert RetrievalNode.Ingest.issue_keys(jira.id, "", 1) == ["P-1"]
      assert RetrievalNode.Ingest.issue_keys(jira.id, "P-2", 9) == ["P-2"]
    end
  end

  test "without credentials a rechunk is cancelled, like any sync" do
    prev = for key <- [:jira, :drive], do: {key, Application.fetch_env!(:retrieval_node, key)}
    on_exit(fn -> for {k, v} <- prev, do: Application.put_env(:retrieval_node, k, v) end)
    Application.put_env(:retrieval_node, :jira, [])
    Application.put_env(:retrieval_node, :drive, [])

    jira = source(:jira_project, "jira", %{identifier: "P"})
    chunk(jira, %{"issue_key" => "P-1"})
    drive = source(:drive_folder, "drive")
    chunk(drive, %{"doc_id" => "d1"})

    for {worker, held} <- [{JiraSync, jira}, {DriveSync, drive}] do
      assert {{:cancel, {:not_configured, [_ | _]}}, _args} =
               run_job(worker, %{"source_id" => held.id, "rechunk" => true})

      assert staged(held) == []
    end
  end

  # The point of it all: an unchanged file's old chunks are replaced, through
  # the same path a sync's rows take.
  describe "a re-chunk end to end" do
    setup do
      root = Path.join(System.tmp_dir!(), "rechunk-#{System.unique_integer([:positive])}")
      prev = Application.get_env(:retrieval_node, :git_mirror_root)
      Application.put_env(:retrieval_node, :git_mirror_root, Path.join(root, "mirrors"))
      src = Path.join(root, "src")
      File.mkdir_p!(src)

      source =
        source(:git_repo, "acme/docs", %{identifier: "file://" <> src, config: %{}})

      on_exit(fn ->
        SourceOwner.stop(source.id)
        Application.put_env(:retrieval_node, :git_mirror_root, prev)
        File.rm_rf(root)
      end)

      for args <- [["init", "-q"], ["config", "user.email", "t@t"], ["config", "user.name", "t"]] do
        {_, 0} = System.cmd("git", ["-C", src | args])
      end

      %{src: src, source: source}
    end

    test "replaces an unchanged markdown file's chunks", %{src: src, source: source} do
      doc = "# Guide\n\nFirst paragraph.\n\nSecond paragraph.\n\nThird paragraph.\n"
      File.write!(Path.join(src, "README.md"), doc)
      {_, 0} = System.cmd("git", ["-C", src, "add", "-A"])
      {_, 0} = System.cmd("git", ["-C", src, "commit", "-qm", "c"])

      assert :ok = perform_job(RepoSync, %{"source_id" => source.id})
      # What the heuristic chunker left: the same file, staged with no language.
      Repo.update_all(PendingChunk, set: [lang: nil])
      SourceOwner.drain(source.id)

      chunks = fn -> Repo.all(from c in Chunk, where: c.source_id == ^source.id) end
      assert length(chunks.()) == 4

      assert {:ok, %{enqueued: 1}} = Rechunk.run()
      assert :ok = perform_job(RepoSync, %{"source_id" => source.id, "full" => true})
      SourceOwner.drain(source.id)

      assert [%{lang: "markdown", context_breadcrumb: "README.md > Guide"} = only] = chunks.()
      assert only.content == String.trim_trailing(doc)
      assert only.metadata["kind"] == "markdown_section"
    end
  end
end
