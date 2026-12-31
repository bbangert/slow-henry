defmodule RetrievalNode.Ingest.RechunkTest do
  # async: false — application env (Req.Test plugs), and owner processes that
  # share the SQL sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureIO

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
    prev = Application.get_env(:retrieval_node, key)
    Application.put_env(:retrieval_node, key, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.put_env(:retrieval_node, key, prev) end)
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
      %{drive: drive}
    end

    defp drive_stub(exports) do
      stub(:drive_req_options, fn conn ->
        case Regex.run(~r{/files/([^/]+)/export\z}, conn.request_path) do
          [_, id] ->
            {status, body} = Map.fetch!(exports, id)
            Plug.Conn.send_resp(conn, status, body)

          nil ->
            Req.Test.json(conn, %{"newStartPageToken" => "tok-1", "changes" => []})
        end
      end)
    end

    test "stages every held document again with force, then syncs", %{drive: drive} do
      drive_stub(%{"d1" => {200, "# One"}, "gone" => {404, "not found"}})

      assert :ok = perform_job(DriveSync, %{"source_id" => drive.id, "rechunk" => true})

      assert [row] = staged(drive)
      assert %{natural_key: "drive:d1", force: true, lang: "markdown", status: "raw"} = row
      assert row.metadata == %{"doc_id" => "d1", "name" => "One"}

      assert Repo.get_by!(SyncState, source_id: drive.id).cursor["start_page_token"] == "tok-1"
    end

    test "a failed export fails the job, after the sync has run", %{drive: drive} do
      drive_stub(%{"d1" => {500, "boom"}, "gone" => {200, "# Back"}})

      assert {{:error, :export_incomplete}, args} =
               run_job(DriveSync, %{"source_id" => drive.id, "rechunk" => true})

      # The retry starts at the document that failed.
      assert args["rechunk_from"] == "d1"
      assert [%{natural_key: "drive:gone"}] = staged(drive)
      assert Repo.get_by!(SyncState, source_id: drive.id).cursor["start_page_token"] == "tok-1"
    end

    test "a rate-limited export stops there, and the re-run resumes there", %{drive: drive} do
      chunk(drive, %{"doc_id" => "a", "name" => "A"})
      drive_stub(%{"a" => {200, "# A"}, "d1" => {429, "slow down"}})

      # "gone" sorts after "d1": the stub would raise if it were exported.
      assert {{:snooze, 60}, args} =
               run_job(DriveSync, %{"source_id" => drive.id, "rechunk" => true})

      assert args == %{"source_id" => drive.id, "rechunk" => true, "rechunk_from" => "d1"}
      assert [%{natural_key: "drive:a"}] = staged(drive)
      assert Repo.get_by!(SyncState, source_id: drive.id).cursor["start_page_token"] == "tok-0"

      # "a" isn't stubbed any more, so exporting it again would raise.
      drive_stub(%{"d1" => {200, "# One"}, "gone" => {404, "not found"}})

      assert :ok = perform_job(DriveSync, args)
      assert ["drive:a", "drive:d1"] = Enum.map(staged(drive), & &1.natural_key)
    end

    test "a feed rate-limited after the re-chunk leaves a plain sync to run", %{drive: drive} do
      stub(:drive_req_options, fn conn ->
        if conn.request_path =~ "export",
          do: Plug.Conn.send_resp(conn, 200, "# Doc"),
          else: Plug.Conn.send_resp(conn, 429, "slow down")
      end)

      assert {{:snooze, 60}, args} =
               run_job(DriveSync, %{"source_id" => drive.id, "rechunk" => true})

      assert args == %{"source_id" => drive.id}
    end

    test "a plain sync snoozes on a rate-limited export, keeping its cursor", %{drive: drive} do
      changes =
        for id <- ["x", "y", "z"] do
          %{
            "fileId" => id,
            "file" => %{
              "id" => id,
              "name" => id,
              "mimeType" => "application/vnd.google-apps.document"
            }
          }
        end

      stub(:drive_req_options, fn conn ->
        cond do
          conn.request_path =~ "/x/export" -> Plug.Conn.send_resp(conn, 200, "# X")
          conn.request_path =~ "/y/export" -> Plug.Conn.send_resp(conn, 429, "slow down")
          conn.request_path =~ "export" -> raise "exported past the rate limit"
          true -> Req.Test.json(conn, %{"newStartPageToken" => "tok-1", "changes" => changes})
        end
      end)

      assert {:snooze, 60} = perform_job(DriveSync, %{"source_id" => drive.id})
      assert [%{natural_key: "drive:x", force: false}] = staged(drive)
      assert Repo.get_by!(SyncState, source_id: drive.id).cursor["start_page_token"] == "tok-0"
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

      assert [%{doc_id: "d1", name: "Renamed again"}] = RetrievalNode.Ingest.drive_docs(drive.id)
    end
  end

  describe "JiraSync with rechunk" do
    test "fetches every held issue by key and stages it with force, then syncs" do
      jira = source(:jira_project, "jira", %{identifier: "P"})
      for n <- 1..60, do: chunk(jira, %{"issue_key" => "P-#{n}"})
      test_pid = self()

      stub(:jira_req_options, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        jql = conn.query_params["jql"]
        send(test_pid, {:jql, jql, conn.query_params["validateQuery"]})

        keys = if jql =~ "key in", do: Regex.scan(~r/P-\d+/, jql), else: []

        Req.Test.json(conn, %{
          "issues" => for([key] <- keys, do: %{"key" => key, "fields" => %{"summary" => key}})
        })
      end)

      assert :ok = perform_job(JiraSync, %{"source_id" => jira.id, "rechunk" => true})

      rows = staged(jira)
      assert length(rows) == 60
      assert Enum.all?(rows, &(&1.force and &1.lang == "text" and &1.status == "raw"))

      # Two pages of keys, then the usual watermark search.
      assert_received {:jql, "key in (" <> _, "warn"}
      assert_received {:jql, "key in (" <> _, "warn"}
      assert_received {:jql, "project = " <> _, nil}
    end

    test "a 429 snoozes the job, which resumes at the batch it stopped on" do
      jira = source(:jira_project, "jira", %{identifier: "P"})
      # Zero-padded, so key order is number order: 50 in the first batch.
      for n <- 101..160, do: chunk(jira, %{"issue_key" => "P-#{n}"})
      test_pid = self()

      jira_stub = fn limited? ->
        stub(:jira_req_options, fn conn ->
          jql = Plug.Conn.fetch_query_params(conn).query_params["jql"]
          send(test_pid, {:jql, jql})
          keys = Regex.scan(~r/P-\d+/, jql)

          if limited?.(jql) do
            Plug.Conn.send_resp(conn, 429, "slow down")
          else
            Req.Test.json(conn, %{
              "issues" => for([key] <- keys, do: %{"key" => key, "fields" => %{}})
            })
          end
        end)
      end

      jira_stub.(&(&1 =~ "P-151"))

      assert {{:snooze, 60}, args} =
               run_job(JiraSync, %{"source_id" => jira.id, "rechunk" => true})

      assert args["rechunk_from"] == "P-151"
      assert length(staged(jira)) == 50

      assert_received {:jql, _}
      assert_received {:jql, _}

      jira_stub.(fn _ -> false end)
      assert :ok = perform_job(JiraSync, args)

      assert_received {:jql, "key in (\"P-151\"" <> _}
      assert length(staged(jira)) == 60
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
