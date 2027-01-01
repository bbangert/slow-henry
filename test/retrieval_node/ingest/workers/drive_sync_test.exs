defmodule RetrievalNode.Ingest.Workers.DriveSyncTest do
  # async: false — application env (the Req.Test plug, the run's time budget).
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Ingest.{DrivePolicy, FileIngest, PendingChunks, SourceOwner}
  alias RetrievalNode.Ingest.Workers.DriveSync
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source, SyncState}

  @doc_mime "application/vnd.google-apps.document"
  @folder_mime "application/vnd.google-apps.folder"
  @old "2026-09-01T00:00:00.000Z"
  @new "2026-10-01T10:00:00.000Z"

  setup do
    env =
      for key <- [:drive, :drive_req_options],
          do: {key, Application.get_env(:retrieval_node, key)}

    on_exit(fn -> for {k, v} <- env, do: Application.put_env(:retrieval_node, k, v || []) end)
    Application.put_env(:retrieval_node, :drive_req_options, plug: {Req.Test, __MODULE__})
    %{source: source!(%{"my_drive" => true})}
  end

  defp doc(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => "Doc #{id}",
        "mimeType" => @doc_mime,
        "modifiedTime" => @new,
        "webViewLink" => "https://docs.test/#{id}",
        "ownedByMe" => true
      },
      attrs
    )
  end

  defp theirs(id, attrs \\ %{}), do: id |> doc(attrs) |> Map.delete("ownedByMe")

  defp folder(id, attrs \\ %{}),
    do: Map.merge(%{"id" => id, "name" => id, "mimeType" => @folder_mime}, attrs)

  # The feed from "t0" on: one page of `changes`, each a file or a raw change.
  defp feed(changes, next \\ "t1") do
    changes = for c <- changes, do: if(c["id"], do: %{"fileId" => c["id"], "file" => c}, else: c)
    %{"t0" => %{"newStartPageToken" => next, "changes" => changes}}
  end

  defp pages(first, second) do
    %{"t0" => %{"changes" => changes}} = feed(first)
    %{"t0" => last} = feed(second)
    %{"t0" => %{"nextPageToken" => "p", "changes" => changes}, "p" => last}
  end

  defp removed(id), do: %{"fileId" => id, "removed" => true}

  # Answers like Drive holding `files`. Options:
  #
  #   * `:changes`: cursor => response to the feed (by default nothing changed);
  #   * `:exports`: doc id => body, or {status, body} (by default some text);
  #   * `:drives`: ids of shared drives;
  #   * `:page`: files per listing page;
  #   * `:labels`: the pages of the Labels API;
  #   * `:fail`: a function of the conn; a {status, body} it returns is the answer.
  #
  # Every request is sent to the test as {:drive, path, params}.
  defp drive(files, opts \\ []) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      path = String.replace_prefix(conn.request_path, "/drive/v3", "")
      send(test, {:drive, path, conn.query_params})

      answer =
        (opts[:fail] && opts[:fail].(conn)) ||
          answer(String.split(path, "/", trim: true), conn.query_params, files, opts)

      case answer do
        {status, body} -> conn |> Plug.Conn.put_status(status) |> respond(body)
        body -> respond(conn, body)
      end
    end)
  end

  defp respond(conn, %{} = body), do: Req.Test.json(conn, body)
  defp respond(conn, body), do: Plug.Conn.send_resp(conn, conn.status || 200, body)

  defp answer(["v2", "labels"], q, _files, opts) do
    at = String.to_integer(q["pageToken"] || "0")
    page = %{"labels" => Enum.at(opts[:labels], at)}
    if Enum.at(opts[:labels], at + 1), do: Map.put(page, "nextPageToken", "#{at + 1}"), else: page
  end

  defp answer(["changes", "startPageToken"], _q, _files, _opts), do: %{"startPageToken" => "t0"}

  defp answer(["changes"], %{"pageToken" => token}, _files, opts),
    do: Map.get(opts[:changes] || %{}, token, %{"newStartPageToken" => token, "changes" => []})

  defp answer(["files"], q, files, opts) do
    matching = Enum.filter(files, &(&1["trashed"] != true and listed?(&1, q)))
    size = opts[:page] || 100
    from = String.to_integer(q["pageToken"] || "0")
    page = %{"files" => Enum.slice(matching, from, size)}

    if length(matching) > from + size,
      do: Map.put(page, "nextPageToken", to_string(from + size)),
      else: page
  end

  defp answer(["files", id, "export"], _q, _files, opts),
    do: Map.get(opts[:exports] || %{}, id, "# #{id}\n\nText of #{id}.")

  defp answer(["files", id], _q, files, _opts),
    do: Enum.find(files, {404, %{}}, &(&1["id"] == id))

  defp answer(["drives", id], _q, _files, opts),
    do: if(id in (opts[:drives] || []), do: %{"id" => id}, else: {404, %{}})

  defp listed?(file, %{"q" => q} = params) do
    doc? = file["mimeType"] == @doc_mime

    cond do
      q =~ "'me' in owners" -> doc? and file["ownedByMe"] == true
      q =~ "sharedWithMe" -> doc? and is_map_key(file, "sharedWithMeTime")
      q =~ "in parents" -> Enum.any?(file["parents"] || [], &(q =~ "'#{&1}' in parents"))
      true -> doc? and file["driveId"] == params["driveId"]
    end
  end

  defp exported(paths \\ []) do
    receive do
      {:drive, path, _params} -> exported([String.split(path, "/") | paths])
    after
      0 -> Enum.sort(for ["", "files", id, "export"] <- paths, do: id)
    end
  end

  defp source!(config) do
    Repo.insert!(%Source{
      source_type: :drive_folder,
      name: "Google Drive",
      identifier: "drive:#{System.unique_integer()}",
      config: config
    })
  end

  defp scope!(source, config),
    do: source |> Source.update_changeset(%{config: config}) |> Repo.update!()

  # A source whose full pass is done: only the feed is read.
  defp passed!(source, due_in_s \\ 3600, account \\ "static") do
    Repo.insert!(%SyncState{
      source_id: source.id,
      cursor: %{
        "start_page_token" => "t0",
        "full_pass_due" => DateTime.utc_now() |> DateTime.add(due_in_s) |> DateTime.to_iso8601(),
        "scope" => DrivePolicy.scope(source.config),
        "account" => account
      }
    })
  end

  defp indexed!(source, id, attrs \\ %{}) do
    metadata = Map.merge(%{"doc_id" => id, "name" => "Doc #{id}", "modified_time" => @new}, attrs)

    Repo.insert!(%Chunk{
      source_id: source.id,
      source_type: :drive_folder,
      chunk_key: "k-#{System.unique_integer()}",
      content_hash: "h",
      content: "old",
      context_breadcrumb: id,
      metadata: metadata
    })
  end

  defp staged(source, status) do
    Repo.all(
      from p in PendingChunk,
        where: p.source_id == ^source.id and p.status == ^status,
        order_by: p.natural_key,
        select: p.natural_key
    )
  end

  defp cursor(source), do: Repo.get_by!(SyncState, source_id: source.id).cursor

  defp move_cursor!(state, token) do
    cursor = Map.put(state.cursor, "start_page_token", token)
    state |> Ecto.Changeset.change(cursor: cursor) |> Repo.update!()
  end

  # Hours until the next full pass.
  defp due_in(source) do
    {:ok, due, 0} = DateTime.from_iso8601(cursor(source)["full_pass_due"])
    round(DateTime.diff(due, DateTime.utc_now()) / 3600)
  end

  # Runs a really inserted job (perform_job/2's has no id to update). Returns its
  # result and the args a re-run would get.
  defp run(source, args \\ %{}) do
    Repo.delete_all(Oban.Job)
    {:ok, job} = Oban.insert(DriveSync.new(Map.put(args, "source_id", source.id)))
    result = DriveSync.perform(job)
    {result, Map.delete(Repo.reload!(job).args, "source_id")}
  end

  defp run_until_done(source, args \\ %{}, runs \\ 1) do
    case run(source, args) do
      {:ok, _args} -> runs
      {{:snooze, 1}, args} when runs < 200 -> run_until_done(source, args, runs + 1)
    end
  end

  defp run_ms(ms) do
    drive = Application.fetch_env!(:retrieval_node, :drive)
    Application.put_env(:retrieval_node, :drive, Keyword.put(drive, :run_ms, ms))
  end

  defp forbidden(reasons),
    do: {403, %{"error" => %{"errors" => for(r <- reasons, do: %{"reason" => r})}}}

  defp limited, do: forbidden(~w(other userRateLimitExceeded))
  defp too_large, do: forbidden(~w(exportSizeLimitExceeded))

  describe "the first sync" do
    test "indexes the Docs the account owns, and seeds the cursor", %{source: source} do
      drive([doc("a"), doc("b"), theirs("c"), doc("d", %{"trashed" => true}), folder("f")])

      assert {:ok, _} = run(source)

      assert staged(source, "raw") == ["drive:a", "drive:b"]
      assert staged(source, "deleted") == []
      assert %{"start_page_token" => "t0", "scope" => %{}} = cursor(source)
      assert due_in(source) == 24
      assert %{last_synced_at: %DateTime{}} = Repo.get_by!(SyncState, source_id: source.id)

      row = Repo.one!(from p in PendingChunk, where: p.natural_key == "drive:a")
      assert %{lang: "markdown", source_type: "drive_folder", raw_content: "# a" <> _} = row

      assert row.metadata == %{
               "doc_id" => "a",
               "name" => "Doc a",
               "modified_time" => @new,
               "url" => "https://docs.test/a"
             }
    end

    test "takes the cursor before listing, and reads the feed from there", %{source: source} do
      edited = doc("a", %{"modifiedTime" => "2026-10-02T00:00:00.000Z"})
      drive([doc("a")], changes: feed([edited]))

      assert {:ok, _} = run(source)
      assert_received {:drive, "/changes/startPageToken", _}
      assert exported() == ["a", "a"]
      assert cursor(source)["start_page_token"] == "t1"
    end

    test "each part of the scope adds its own Docs, and only those", %{source: source} do
      files = [
        doc("mine"),
        theirs("shared", %{"sharedWithMeTime" => @old}),
        theirs("in-drive", %{"driveId" => "drv", "parents" => ["drv"]}),
        theirs("in-folder", %{"parents" => ["top"]}),
        folder("sub", %{"parents" => ["top"]}),
        theirs("below", %{"parents" => ["sub"]}),
        folder("top"),
        theirs("elsewhere", %{"parents" => ["other"]}),
        folder("deep", %{"driveId" => "drv2", "parents" => ["drv2"]}),
        theirs("in-drive-folder", %{"driveId" => "drv2", "parents" => ["deep"]}),
        theirs("beside", %{"driveId" => "drv2", "parents" => ["drv2"]})
      ]

      for {scope, expected} <- [
            {%{"my_drive" => true}, ~w(mine)},
            {%{"my_drive" => false, "shared_with_me" => true}, ~w(shared)},
            {%{"my_drive" => false, "include" => ["drv"]}, ~w(in-drive)},
            {%{"my_drive" => false, "include" => ["top"]}, ~w(below in-folder)},
            {%{"my_drive" => false, "include" => ["deep"]}, ~w(in-drive-folder)},
            {%{"my_drive" => true, "shared_with_me" => true, "include" => ["drv", "sub"]},
             ~w(below in-drive mine shared)}
          ] do
        source = source!(scope)
        drive(files, drives: ["drv", "drv2"])
        assert {:ok, _} = run(source)
        assert staged(source, "raw") == Enum.map(expected, &"drive:#{&1}")

        # The feed decides by the same rule as the listings.
        Repo.delete_all(PendingChunk)
        drive(files, drives: ["drv", "drv2"], changes: feed(files))
        assert {:ok, _} = run(source)
        assert staged(source, "raw") == Enum.map(expected, &"drive:#{&1}")
      end

      assert staged(source, "raw") == []
    end

    test "asks for shared drives in every listing and feed request", %{source: source} do
      source = scope!(source, %{"my_drive" => true, "include" => ["drv", "fold"]})
      drive([folder("fold", %{"driveId" => "drv2"})], drives: ["drv"])
      assert {:ok, _} = run(source)

      listings =
        for _ <- 1..3 do
          assert_received {:drive, "/files", %{"supportsAllDrives" => "true"} = params}
          assert params["includeItemsFromAllDrives"] == "true"
          assert params["q"] =~ "trashed = false"
          assert params["q"] =~ "mimeType = '#{@doc_mime}'"
          if params["q"] =~ "in parents", do: assert(params["q"] =~ "'#{@folder_mime}'")
          Map.take(params, ["corpora", "driveId"])
        end

      in_drive = &%{"corpora" => "drive", "driveId" => &1}
      assert listings == [%{"corpora" => "user"}, in_drive.("drv"), in_drive.("drv2")]

      assert_received {:drive, "/changes", params}
      flags = ~w(supportsAllDrives includeItemsFromAllDrives includeCorpusRemovals)
      assert params |> Map.take(flags) |> Map.values() == ~w(true true true)
    end

    test "an include that can't be read is logged, and the rest is synced", %{source: source} do
      source = scope!(source, %{"my_drive" => true, "include" => ["nope", "doc", "fold"]})
      drive([doc("doc"), folder("fold"), theirs("in", %{"parents" => ["fold"]})])

      log = capture_log(fn -> assert {:ok, _} = run(source) end)

      assert log =~ "include nope passed over"
      assert log =~ "include doc passed over"
      assert staged(source, "raw") == ["drive:doc", "drive:in"]
    end

    test "a source without a scope is left alone, and says why" do
      source = source!(%{})
      indexed!(source, "a")
      drive([])

      log = capture_log(fn -> assert {{:cancel, :no_scope}, _} = run(source) end)

      assert log =~ "Declare [drive] in sources.toml"
      assert Repo.all(PendingChunk) == []
      refute_received {:drive, _, _}
    end
  end

  describe "a full pass" do
    test "exports only what changed, and drops what left the scope", %{source: source} do
      indexed!(source, "same")
      indexed!(source, "edited", %{"modified_time" => @old})
      indexed!(source, "renamed", %{"name" => "Before"})
      indexed!(source, "from-before", %{"modified_time" => nil})
      indexed!(source, "given-away")
      indexed!(source, "trashed")
      indexed!(source, "deleted")

      docs = for id <- ~w(same edited renamed from-before), do: doc(id)
      drive([theirs("given-away"), doc("trashed", %{"trashed" => true}) | docs])

      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:edited", "drive:from-before", "drive:renamed"]
      assert staged(source, "deleted") == ["drive:deleted", "drive:given-away", "drive:trashed"]
      # Only what the listings didn't settle is looked up.
      assert_received {:drive, "/files/given-away", _}
      refute_received {:drive, "/files/same", _}
      # Applying them is the owner's.
      assert Repo.aggregate(Chunk, :count) == 7
    end

    test "a Doc missing from the listings is kept when Drive still has it", %{source: source} do
      indexed!(source, "a")
      # A listing that came back incomplete.
      empty = fn conn ->
        if conn.request_path == "/drive/v3/files", do: {200, %{"files" => []}}
      end

      drive([doc("a")], fail: empty)

      assert {:ok, _} = run(source)
      assert Repo.all(PendingChunk) == []
    end

    test "is due daily, and at once for a new scope", %{source: source} do
      passed!(source)
      drive([doc("a")])
      assert {:ok, _} = run(source)
      refute_received {:drive, "/files", _}

      Repo.delete_all(SyncState)
      passed!(source, -1)
      assert {:ok, _} = run(source)
      assert_received {:drive, "/files", _}
      assert {:ok, _} = run(source)
      refute_received {:drive, "/files", _}

      source = scope!(source, %{"my_drive" => false, "shared_with_me" => true})
      assert {:ok, _} = run(source)
      assert_received {:drive, "/files", _}
      assert [_] = Enum.uniq(staged(source, "deleted"))
      assert cursor(source)["scope"]["shared_with_me"]
    end

    test "a scope changed halfway starts the pass over", %{source: source} do
      run_ms(0)
      drive([doc("a"), theirs("b", %{"sharedWithMeTime" => @old})])
      assert {{:snooze, 1}, %{"pass" => %{"scope" => %{"my_drive" => true}}} = args} = run(source)

      source = scope!(source, %{"my_drive" => false, "shared_with_me" => true})
      run_until_done(source, args)

      assert staged(source, "raw") == ["drive:a", "drive:b"]
      assert staged(source, "deleted") == ["drive:a"]
    end

    test "going back to the old scope halfway repairs what was changed", %{source: source} do
      old = source
      passed!(source)
      indexed!(source, "a")
      files = [doc("a"), theirs("b", %{"sharedWithMeTime" => @old})]
      drive(files)
      run_ms(0)
      source = scope!(source, %{"my_drive" => false, "shared_with_me" => true})
      assert {{:snooze, 1}, args} = run(source)
      assert staged(source, "raw") == ["drive:b"]

      run_until_done(scope!(source, old.config), args)
      assert staged(source, "deleted") == ["drive:b"]
    end

    test "starts without what was tried in another scope", %{source: source} do
      # The same feed page is read in each scope, and never finished.
      changes = feed([doc("a"), doc("b", %{"sharedWithMeTime" => @old})])
      drive([doc("a")], changes: changes, exports: %{"b" => limited()})
      passed!(source)
      assert {{:snooze, 60}, args} = run(source)

      shared = scope!(source, %{"my_drive" => false, "shared_with_me" => true})
      assert {{:snooze, 60}, args} = run(shared, args)
      assert staged(source, "deleted") == ["drive:a"]

      Repo.delete_all(from p in PendingChunk, where: p.status == "raw")
      assert {{:snooze, 60}, _} = run(scope!(shared, source.config), args)
      assert staged(source, "raw") == ["drive:a"]
    end

    test "restarts a listing whose page token has expired", %{source: source} do
      files = for n <- 1..3, do: doc("d#{n}")
      drive(files, page: 2, fail: &if(&1.query_params["pageToken"] == "2", do: {400, %{}}))

      assert {{:error, {:drive_http, 400, _}}, args} = run(source)
      assert %{"page" => nil, "todo" => [_]} = args["pass"]

      drive(files, page: 2)
      assert {:ok, _} = run(source, args)
      assert staged(source, "raw") == ["drive:d1", "drive:d2", "drive:d3"]
    end
  end

  describe "another Google account" do
    setup :restore_google

    defp restore_google(_context) do
      google = Application.get_env(:retrieval_node, :google, [])
      options = Application.fetch_env!(:retrieval_node, :google_req_options)

      on_exit(fn ->
        Application.put_env(:retrieval_node, :google, google)
        Application.put_env(:retrieval_node, :google_req_options, options)
      end)
    end

    # The account is told by its refresh token. Nothing asks for an access token
    # here but the sync, which is given one.
    defp connect(refresh_token) do
      Application.put_env(:retrieval_node, :google,
        client_id: "cid",
        client_secret: "csecret",
        refresh_token: refresh_token
      )

      Application.put_env(:retrieval_node, :google_req_options,
        plug: {Req.Test, __MODULE__.Token}
      )

      Req.Test.stub(__MODULE__.Token, fn conn ->
        Req.Test.json(conn, %{"access_token" => "tok", "expires_in" => 3600})
      end)

      Req.Test.allow(__MODULE__.Token, self(), GenServer.whereis(OAuth))
      OAuth.invalidate()
      on_exit(&OAuth.invalidate/0)
    end

    test "starts over: a new cursor, its Docs, and none that it can't see", ctx do
      %{source: source} = ctx
      connect("one")
      drive([doc("a")])
      assert {:ok, _} = run(source)
      account = cursor(source)["account"]
      refute account =~ "one"

      indexed!(source, "a")
      Repo.delete_all(PendingChunk)
      source |> then(&Repo.get_by!(SyncState, source_id: &1.id)) |> move_cursor!("t9")
      connect("two")
      drive([doc("b")])
      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:b"]
      assert staged(source, "deleted") == ["drive:a"]
      assert %{"start_page_token" => "t0", "account" => other} = cursor(source)
      assert other != account
    end

    test "doesn't go on with the pass left halfway", %{source: source} do
      connect("one")
      run_ms(0)
      files = for n <- 1..3, do: doc("d#{n}")
      drive(files, page: 1)
      assert {{:snooze, 1}, %{"pass" => %{}} = args} = run(source)

      # Not even if the run that finds out fails.
      connect("two")
      drive(files, fail: fn _conn -> {500, "no"} end)
      assert {{:error, _}, after_switch} = run(source, args)
      refute after_switch["pass"]

      drive([doc("b")])
      run_until_done(source, after_switch)
      assert "drive:b" in staged(source, "raw")
    end

    test "connected during a listing: the next run starts over at once", ctx do
      %{source: source} = ctx
      connect("one")
      indexed!(source, "a")
      test = self()

      # The Docs of "one" are met before "two", who can't see them, is connected.
      drive([doc("a")],
        fail: fn conn ->
          if conn.request_path == "/drive/v3/changes" and is_nil(Process.get(:switched)) do
            Process.put(:switched, true)
            assert self() == test
            connect("two")
          end

          nil
        end
      )

      assert {{:snooze, 1}, args} = run(source)
      assert staged(source, "deleted") == []

      drive([doc("b")])
      assert {:ok, _} = run(source, args)
      assert staged(source, "deleted") == ["drive:a"]
      assert "drive:b" in staged(source, "raw")
    end

    test "may have made a cursor that doesn't say whose it is", %{source: source} do
      passed!(source, 3600, nil)
      drive([doc("a")])
      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:a"]
      assert cursor(source)["account"] == "static"
    end

    test "the same one goes on", %{source: source} do
      connect("one")
      drive([])
      assert {:ok, _} = run(source)
      drive([doc("a")])
      assert {:ok, _} = run(source)
      assert staged(source, "raw") == []
    end
  end

  describe "checking what is held" do
    test "covers every Doc, in batches", %{source: source} do
      ids = for n <- 101..220, do: "d#{n}"
      for id <- ids, do: indexed!(source, id)
      drive([])
      assert {:ok, _} = run(source)
      assert staged(source, "deleted") == Enum.map(ids, &"drive:#{&1}")
    end

    test "keeps a Doc, or what is below a folder, that Drive won't show", %{source: source} do
      source = scope!(source, %{"my_drive" => false, "include" => ["top"]})
      for id <- ~w(hidden below beneath), do: indexed!(source, id)

      refuse = fn conn ->
        if conn.request_path in ["/drive/v3/files/hidden", "/drive/v3/files/sub"],
          do: forbidden(~w(somethingElse))
      end

      # Drive also answers 404, as for "unseen", when the account has no access.
      below = theirs("below", %{"parents" => ["sub"]})
      beneath = theirs("beneath", %{"parents" => ["unseen"]})
      drive([folder("top"), below, beneath], fail: refuse)
      log = capture_log(fn -> assert {:ok, _} = run(source) end)

      assert log =~ "doc=hidden passed over"
      assert log =~ "doc=below passed over"
      assert log =~ "doc=beneath passed over"
      assert Repo.all(PendingChunk) == []
      assert due_in(source) == 24
    end

    # The owner may be at it, or have given up: neither outcome is counted on.
    test "a row at its last attempt settles nothing about its Doc" do
      for status <- ["raw", "deleted"], chunk? <- [true, false], in_scope? <- [true, false] do
        source = source!(%{"my_drive" => true})
        passed!(source)
        if chunk?, do: indexed!(source, "a")

        Repo.insert!(%PendingChunk{
          source: "drive",
          source_id: source.id,
          source_type: "drive_folder",
          natural_key: "drive:a",
          status: status,
          content_hash: if(status == "raw", do: "h"),
          attempts: SourceOwner.max_file_attempts(),
          metadata: %{"doc_id" => "a", "name" => "Doc a", "modified_time" => @new}
        })

        drive([], changes: feed([if(in_scope?, do: doc("a"), else: removed("a"))]))
        assert {:ok, _} = run(source)
        expected = if in_scope?, do: "raw", else: "deleted"
        newest = from p in PendingChunk, where: p.source_id == ^source.id and p.attempts == 0
        assert [%{status: ^expected}] = Repo.all(newest)
      end
    end
  end

  # Whatever the position a run stops at, the next one goes on from there: with
  # no time at all, each run still does one thing, and nothing twice.
  test "runs out of time snooze, and together do what one would", %{source: source} do
    source = scope!(source, %{"my_drive" => true, "include" => ["top"]})
    for id <- ~w(x y), do: indexed!(source, id)
    indexed!(source, "kept")

    files =
      for(n <- 1..5, do: doc("d#{n}")) ++
        [doc("kept"), doc("x", %{"trashed" => true}), folder("top")] ++
        for(n <- 1..3, do: theirs("t#{n}", %{"parents" => ["top"]})) ++
        [folder("sub", %{"parents" => ["top"]}), theirs("s", %{"parents" => ["sub"]})]

    changes = pages([doc("c1"), doc("c2")], [doc("c3")])

    # "big" can't be exported, so nothing but the position says it was tried.
    files = [doc("big") | files]
    drive(files, page: 2, changes: changes, exports: %{"big" => too_large()})
    run_ms(0)

    capture_log(fn -> assert run_until_done(source) > 12 end)

    raw = ~w(c1 c2 c3 d1 d2 d3 d4 d5 s t1 t2 t3)
    assert exported() == ["big" | raw]
    assert staged(source, "raw") == Enum.map(raw, &"drive:#{&1}")
    assert staged(source, "deleted") == ["drive:x", "drive:y"]
    assert cursor(source)["start_page_token"] == "t1"
  end

  # No page of work, however long, may be started over by every run.
  test "a run stops between any two lookups, and the next asks nothing again", ctx do
    chain = for n <- 1..8, do: folder("f#{n}", %{"parents" => ["f#{n + 1}"]})
    source = scope!(ctx.source, %{"my_drive" => false, "include" => ~w(f9 i1 i2 i3)})
    for id <- ~w(h1 h2 h3 h4), do: indexed!(source, id)
    others = for id <- ~w(f9 i1 i2 i3), do: folder(id)
    held = for id <- ~w(h1 h2 h3 h4), do: theirs(id, %{"parents" => ["i1"]})
    deep = theirs("deep", %{"parents" => ["f1"]})
    # In the feed only, so that its folders are looked up, not listed.
    unlisted = &if(&1.request_path == "/drive/v3/files", do: {200, %{"files" => []}})
    drive(chain ++ others ++ held, changes: feed([deep]), fail: unlisted)
    run_ms(0)

    assert run_until_done(source) >= 8 + 4 + 4
    assert staged(source, "raw") == ["drive:deep"]
    assert staged(source, "deleted") == []

    for id <- ~w(f1 f2 f3 f4 f5 f6 f7 f8 h1 h2 h3 h4 i2 i3) do
      path = "/files/" <> id
      assert_received {:drive, ^path, _}
      refute_received {:drive, ^path, _}
    end
  end

  test "folders looked up aren't kept for the next run because a Doc was passed over", ctx do
    source = scope!(ctx.source, %{"my_drive" => true, "include" => ["top"]})
    passed!(source)
    changes = feed([theirs("x", %{"parents" => ["f"]}), doc("a")])
    drive([folder("f", %{"parents" => ["gone"]})], changes: changes, exports: %{"a" => limited()})

    assert {{:snooze, 60}, args} = run(source)
    refute is_map_key(args, "parents")
  end

  test "what was tried of one page says nothing about another", %{source: source} do
    passed!(source)
    drive([], changes: feed([doc("a"), doc("b")]), exports: %{"b" => limited()})
    assert {{:snooze, 60}, %{"tried" => tried}} = run(source)

    # A crash after the cursor moved on leaves the old page's note behind.
    Repo.delete_all(SyncState)
    Repo.delete_all(PendingChunk)
    passed!(source)
    drive([], changes: feed([doc("a")]))
    assert {:ok, _} = run(source, %{"tried" => %{tried | "of" => "before"}})
    assert staged(source, "raw") == ["drive:a"]
  end

  describe "label filters" do
    @classified %{"label" => "classification", "values" => ["PUBLIC", "Internal"]}

    setup %{source: source} do
      %{source: filter!(source, [Map.put(@classified, "unlabeled", true)])}
    end

    defp filter!(source, filters),
      do: scope!(source, %{"my_drive" => true, "include_labels" => filters})

    defp named(id, key, name, attrs \\ %{}),
      do: Map.merge(%{"id" => id, "properties" => %{key => name}}, attrs)

    defp label(id, title, choices, attrs \\ %{}) do
      choices = for {id, name} <- choices, do: named(id, "displayName", name)
      level = %{"id" => "level", "selectionOptions" => %{"choices" => choices}}
      named(id, "title", title, Map.merge(%{"fields" => [%{"id" => "note"}, level]}, attrs))
    end

    # On two pages, as the account's labels may be.
    defp labels(choices \\ [{"pub", "Public"}, {"int", "Internal"}, {"sec", "Secret"}]),
      do: [[label("other", "Team", [])], [label("cls", "Classification", choices)]]

    defp labelled(id, labels, attrs \\ %{}) do
      labels =
        for {label, choices} <- labels,
            do: %{"id" => label, "fields" => %{"level" => %{"selection" => choices}}}

      attrs
      |> Map.merge(%{
        "capabilities" => %{"canReadLabels" => true},
        "labelInfo" => %{"labels" => labels}
      })
      |> then(&doc(id, &1))
    end

    test "index only what passes, and fail closed on what can't be judged", ctx do
      files = [
        labelled("public", %{"cls" => ["pub"]}),
        labelled("both", %{"cls" => ["pub", "int"]}),
        labelled("unlabelled", %{}),
        doc("no-info", %{"capabilities" => %{"canReadLabels" => true}}),
        labelled("secret", %{"cls" => ["sec"]}),
        labelled("mixed", %{"cls" => ["pub", "sec"]}),
        labelled("no-choice", %{"cls" => []}),
        doc("unreadable", %{"capabilities" => %{"canReadLabels" => false}})
      ]

      for {source, expected} <- [
            {ctx.source, ~w(both no-info public unlabelled)},
            {filter!(source!(%{}), [Map.put(@classified, "unlabeled", false)]), ~w(both public)},
            {filter!(source!(%{}), [
               %{"label" => "Classification", "values" => [], "unlabeled" => true}
             ]), ~w(no-info unlabelled)}
          ] do
        # By the listings, then by the feed.
        drive(files, labels: labels())
        assert {:ok, _} = run(source)
        assert staged(source, "raw") == Enum.map(expected, &"drive:#{&1}")

        Repo.delete_all(PendingChunk)
        drive(files, labels: labels(), changes: feed(files))
        assert {:ok, _} = run(source)
        assert staged(source, "raw") == Enum.map(expected, &"drive:#{&1}")
      end
    end

    test "every filter must pass", %{source: source} do
      team = %{"label" => "Team", "values" => ["Cloud"], "unlabeled" => false}
      source = filter!(source, [Map.put(@classified, "unlabeled", true), team])
      [[_], [classification]] = labels()

      drive(
        [
          labelled("a", %{"team" => ["c"]}),
          labelled("b", %{"cls" => ["pub"]}),
          labelled("c", %{"cls" => ["sec"], "team" => ["c"]})
        ],
        labels: [[classification, label("team", "Team", [{"c", "Cloud"}])]]
      )

      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:a"]
    end

    test "every request for files that are judged names the labels", %{source: source} do
      indexed!(source, "held")
      held = labelled("held", %{"cls" => ["sec"]})
      # Not in the listing, so looked up.
      drive([theirs("held", Map.delete(held, "ownedByMe"))], labels: labels())
      assert {:ok, _} = run(source)
      assert staged(source, "deleted") == ["drive:held"]

      for path <- ["/files", "/files/held", "/changes"] do
        assert_received {:drive, ^path, %{"includeLabels" => "cls", "fields" => fields}}
        assert fields =~ "labelInfo,capabilities(canReadLabels)"
      end

      assert_received {:drive, "/v2/labels", %{"view" => "LABEL_VIEW_FULL"}}
      assert_received {:drive, "/v2/labels", %{"pageToken" => "1"}}
    end

    test "were another account's when it was replaced meanwhile: judged anew", ctx do
      restore_google(ctx)

      for {args, old} <- [{%{}, "old-1"}, {%{"rechunk" => true}, "old-2"}] do
        source = filter!(source!(%{}), [Map.put(@classified, "unlabeled", false)])
        connect("one #{old}")
        files = [labelled("a", %{"cls" => ["pub"]})]

        # Answers with the label ids of "one", after which "two" is connected.
        drive(files,
          labels: [[label(old, "Classification", [{"p", "Public"}, {"i", "Internal"}])]],
          fail: fn conn ->
            if conn.request_path == "/v2/labels", do: connect("two #{old}")
            nil
          end
        )

        assert {{:snooze, 1}, args} = run(source, args)
        assert staged(source, "raw") == []

        drive(files, labels: labels())
        assert {:ok, _} = run(source, args)
        assert staged(source, "raw") == ["drive:a"]
      end
    end

    test "without any, no labels are asked for" do
      drive([doc("a")])
      assert {:ok, _} = run(source!(%{"my_drive" => true}))
      assert_received {:drive, "/files", params}
      refute is_map_key(params, "includeLabels")
      refute params["fields"] =~ "label"
      refute_received {:drive, "/v2/labels", _}
    end

    test "a label put on or taken off is followed, by the feed and by a pass", ctx do
      %{source: source} = ctx
      drive([], labels: labels())
      assert {:ok, _} = run(source)
      indexed!(source, "a")
      secret = labelled("a", %{"cls" => ["sec"]})

      drive([secret], labels: labels(), changes: feed([secret]))
      assert {:ok, _} = run(source)
      assert staged(source, "deleted") == ["drive:a"]
      Repo.delete_all(PendingChunk)

      # Nothing in the feed: the next pass is what sees it.
      Repo.get_by!(SyncState, source_id: source.id)
      |> SyncState.changeset(%{cursor: %{cursor(source) | "full_pass_due" => @old}})
      |> Repo.update!()

      drive([secret], labels: labels())
      assert {:ok, _} = run(source)
      assert staged(source, "deleted") == ["drive:a"]
    end

    test "a new filter, or one that now means another choice, is a new scope", ctx do
      %{source: source} = ctx
      files = [labelled("a", %{"cls" => ["pub"]}), labelled("b", %{"cls" => ["new"]})]
      drive(files, labels: labels())
      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:a"]
      exported()

      assert {:ok, _} = run(source)
      refute_received {:drive, "/files", _}

      drive(files, labels: labels([{"new", "Public"}, {"int", "Internal"}]))
      assert {:ok, _} = run(source)
      assert "drive:b" in staged(source, "raw")
      assert staged(source, "deleted") == ["drive:a"]
      exported()

      assert {:ok, _} = run(filter!(source, []))
      assert exported() == ["a"]
    end

    test "that can't be resolved stop the sync before anything is changed", %{source: source} do
      indexed!(source, "a")
      choices = [{"pub", "Public"}, {"int", "Internal"}]
      disabled = %{"lifecycle" => %{"state" => "DISABLED"}}
      twice = [label("one", "Classification", choices), label("two", "Classification", choices)]

      for {labels, problem} <- [
            {[], ~s(no label "classification" in use)},
            {[label("cls", "Classification", choices, disabled)], "no label"},
            {twice, "several labels are called"},
            {[label("cls", "Classification", [{"pub", "Public"}])], ~s(has no choice "Internal")},
            {[named("cls", "title", "Classification")], "has no field with choices"}
          ] do
        drive([labelled("a", %{"cls" => ["sec"]})], labels: [labels])
        log = capture_log(fn -> assert {{:cancel, {:label_filters, _}}, _} = run(source) end)
        assert log =~ "include_labels: "
        assert log =~ problem
      end

      # The credentials were granted before, without the scope for labels.
      for denied <- [{403, %{}}, forbidden(~w(insufficientPermissions))] do
        drive([], fail: fn conn -> if conn.request_path == "/v2/labels", do: denied end)
        log = capture_log(fn -> assert {{:cancel, {:label_filters, _}}, _} = run(source) end)
        assert log =~ "drive.labels.readonly"
      end

      drive([], fail: fn conn -> if conn.request_path == "/v2/labels", do: {429, %{}} end)
      assert {{:snooze, 60}, _} = run(source)
      drive([], fail: fn conn -> if conn.request_path == "/v2/labels", do: {500, %{}} end)
      assert {{:error, {:drive_http, 500, _}}, _} = run(source)

      assert Repo.all(PendingChunk) == []
      refute Repo.get_by(SyncState, source_id: source.id)
      refute_received {:drive, "/files", _}
    end

    test "a re-chunk exports nothing that doesn't pass, or before that is known", ctx do
      %{source: source} = ctx
      for id <- ~w(pub sec hidden gone), do: indexed!(source, id)
      files = [labelled("pub", %{"cls" => ["pub"]}), labelled("sec", %{"cls" => ["sec"]})]
      files = [doc("hidden") | files]
      rechunk = %{"rechunk" => true}

      for answer <- [{403, %{}}, {500, %{}}, {429, %{}}] do
        drive(files, fail: fn conn -> if conn.request_path == "/v2/labels", do: answer end)
        capture_log(fn -> assert {_outcome, ^rechunk} = run(source, rechunk) end)
        assert exported() == []
        assert Repo.all(PendingChunk) == []
      end

      # Nothing listed: what is staged can only come from the re-chunk.
      limited = fn conn -> if conn.request_path == "/drive/v3/files", do: {429, %{}} end
      drive(files, labels: labels(), fail: limited)
      assert {{:snooze, 60}, _} = run(source, rechunk)
      assert exported() == ["pub"]
      assert staged(source, "raw") == ["drive:pub"]
      assert staged(source, "deleted") == ["drive:hidden", "drive:sec"]
    end

    test "a disabled label or field doesn't count, a disabled choice does", %{source: source} do
      off = %{"lifecycle" => %{"state" => "DISABLED"}}
      old = label("old", "Classification", [], off)
      old_field = Map.merge(off, %{"id" => "was", "selectionOptions" => %{"choices" => []}})
      old_choice = named("was-pub", "displayName", "Public", off)

      [[_], [label]] = labels()
      label = update_in(label["fields"], &[old_field | &1])
      choices = ["fields", Access.at(2), "selectionOptions", "choices"]
      label = update_in(label, choices, &[old_choice | &1])

      drive([labelled("a", %{"cls" => ["pub"]}), labelled("b", %{"cls" => ["was-pub"]})],
        labels: [[old, label]]
      )

      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:a", "drive:b"]
    end

    test "a pass goes on over several runs, until a choice changes", %{source: source} do
      files = for n <- 1..4, do: labelled("d#{n}", %{"cls" => ["pub"]})
      drive(files, labels: labels(), page: 1)
      run_ms(0)
      assert run_until_done(source) < 20
      assert exported() == ~w(d1 d2 d3 d4)

      source = filter!(source!(%{}), [Map.put(@classified, "unlabeled", true)])
      assert {{:snooze, 1}, args} = run(source)

      assert {{:snooze, 1}, %{"pass" => %{"scope" => scope, "met" => met}} = args} =
               run(source, args)

      assert met != %{}

      drive(files, labels: labels([{"pub", "Internal"}, {"new", "Public"}]), page: 1)
      assert {{:snooze, 1}, %{"pass" => pass}} = run(source, args)
      assert pass["scope"] != scope
      assert pass["met"] == %{}
    end
  end

  describe "the changes feed" do
    setup %{source: source} do
      passed!(source)
      :ok
    end

    test "is read to its end, the cursor following page by page", %{source: source} do
      for id <- ~w(removed trashed given-away), do: indexed!(source, id)

      # Out of the feed's sight, but still readable and in scope.
      left = Map.put(removed("left"), "file", doc("left"))
      # About a shared drive, not a file.
      drive_change = %{"changeType" => "drive", "driveId" => "drv", "removed" => true}
      first = [doc("edited"), removed("removed"), removed("never-held"), left, drive_change]
      trashed = doc("trashed", %{"trashed" => true})
      drive([], changes: pages(first, [trashed, theirs("given-away"), theirs("not-mine")]))

      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:edited", "drive:left"]
      assert staged(source, "deleted") == ["drive:given-away", "drive:removed", "drive:trashed"]
      assert cursor(source)["start_page_token"] == "t1"
    end

    test "only the last of several changes to a file counts", %{source: source} do
      drive([], changes: feed([doc("a"), removed("b"), removed("a"), doc("b")]))
      assert {:ok, _} = run(source)
      assert staged(source, "raw") == ["drive:b"]
      assert staged(source, "deleted") == []
    end

    test "a Doc dropped but not yet applied is exported when it comes back", %{source: source} do
      indexed!(source, "a")
      drive([], changes: feed([removed("a")], "t0"))
      assert {:ok, _} = run(source)
      drive([], changes: feed([doc("a")]))
      assert {:ok, _} = run(source)

      assert staged(source, "raw") == ["drive:a"]
    end

    test "a binary export, or a Doc gone by then, drops what was indexed", %{source: source} do
      exports = %{"bin" => <<0, 255, 216, 0>>, "gone" => {404, %{}}}
      drive([], changes: feed([doc("bin"), doc("gone")]), exports: exports)

      assert {:ok, _} = run(source)
      assert staged(source, "raw") == []
      assert staged(source, "deleted") == ["drive:bin", "drive:gone"]
    end
  end

  describe "a Doc that can't be exported" do
    setup %{source: source} do
      passed!(source)
      %{changes: feed([doc("a"), doc("b"), doc("c")])}
    end

    test "refused: is passed over, and the cursor moves on", %{source: source, changes: changes} do
      indexed!(source, "b", %{"modified_time" => @old})
      drive([], changes: changes, exports: %{"b" => too_large()})

      log = capture_log(fn -> assert {:ok, _} = run(source) end)

      assert log =~ "doc=b passed over"
      refute log =~ "Doc b"
      assert staged(source, "raw") == ["drive:a", "drive:c"]
      assert staged(source, "deleted") == []
      assert cursor(source)["start_page_token"] == "t1"
    end

    test "failed: holds nothing up, and brings the next full pass forward", ctx do
      %{source: source} = ctx
      Repo.delete_all(SyncState)
      passed!(source, 20 * 3600)
      drive([], changes: ctx.changes, exports: %{"b" => {500, "boom"}})

      capture_log(fn -> assert {:ok, _} = run(source) end)
      assert staged(source, "raw") == ["drive:a", "drive:c"]
      assert cursor(source)["start_page_token"] == "t1"
      assert due_in(source) == 1

      # More failures don't push it back.
      Repo.delete_all(SyncState)
      passed!(source, 60)
      capture_log(fn -> assert {:ok, _} = run(source) end)
      assert due_in(source) == 0
    end

    test "failed during a full pass: the next one is in an hour", %{source: source} do
      Repo.delete_all(SyncState)
      indexed!(source, "held")
      lookup = &if(&1.request_path == "/drive/v3/files/held", do: {503, "no"})

      for opts <- [[exports: %{"a" => {500, "boom"}}], [fail: lookup]], ms <- [0, 60_000] do
        Repo.delete_all(SyncState)
        Repo.delete_all(PendingChunk)
        run_ms(ms)
        drive([doc("a"), doc("z")], opts)
        capture_log(fn -> run_until_done(source) end)
        assert "drive:z" in staged(source, "raw")
        assert due_in(source) == 1
      end
    end

    test "rate limited: stops there, and goes on there; an edit is exported again", ctx do
      %{source: source} = ctx
      drive([], changes: ctx.changes, exports: %{"b" => limited()})
      assert {{:snooze, 60}, args} = run(source)
      assert exported() == ~w(a b)
      assert cursor(source)["start_page_token"] == "t0"

      edited = doc("a", %{"modifiedTime" => "2026-10-02"})
      drive([], changes: feed([edited, doc("b"), doc("c")]))
      assert {:ok, _} = run(source, args)
      assert exported() == ~w(a b c)

      # So is any other change, which may keep the modified time.
      for change <- [theirs("a"), doc("a", %{"trashed" => true})] do
        source = source!(%{"my_drive" => true})
        passed!(source)
        indexed!(source, "a")
        drive([], changes: feed([change, doc("b"), doc("c")]))
        assert {:ok, _} = run(source, Map.take(args, ["tried"]))
        assert staged(source, "deleted") == ["drive:a"]
      end
    end

    test "refused credentials stop the run at the first Doc", ctx do
      scopes = forbidden(~w(other insufficientPermissions))

      for answer <- [{401, "no"}, scopes] do
        drive([], changes: ctx.changes, exports: %{"a" => answer})
        assert {{:error, _}, _} = run(ctx.source)
        assert exported() == ["a"]
        assert cursor(ctx.source)["start_page_token"] == "t0"
      end
    end
  end

  test "a failing or rate-limited request stops the run and moves nothing" do
    for path <- ~w(changes/startPageToken drives/fold files/fold files files/held changes),
        {answer, expected} <- [{limited(), {:snooze, 60}}, {{500, "no"}, :error}],
        # The one request about a single Doc; see above.
        {path, expected} != {"files/held", :error} do
      source = source!(%{"my_drive" => true, "include" => ["fold"]})
      indexed!(source, "held")

      drive([folder("fold")],
        fail: fn conn -> if conn.request_path == "/drive/v3/" <> path, do: answer end
      )

      assert {result, _args} = run(source)
      if expected == :error, do: assert({:error, _} = result), else: assert(result == expected)
      assert Repo.get_by!(SyncState, source_id: source.id).last_synced_at == nil
      # By then the pass is done, and dropped what Drive no longer has.
      pass_done? = path == "changes"
      assert is_binary(cursor(source)["full_pass_due"]) == pass_done?
      assert staged(source, "deleted") == if(pass_done?, do: ["drive:held"], else: [])
    end
  end

  test "wakes the owner even when nothing changed", %{source: source} do
    drive([doc("a")])
    assert {:ok, _} = run(source)

    # The notification was lost; the row waits, and counts as held.
    Application.put_env(:retrieval_node, :source_owner_notify, true)
    on_exit(fn -> Application.put_env(:retrieval_node, :source_owner_notify, false) end)
    assert {:ok, _} = run(source)
    assert exported() == ["a"]
    assert is_pid(SourceOwner.whereis(source.id))
    assert {:ok, _} = SourceOwner.drain(source.id)
    assert [%{context_breadcrumb: _}] = Repo.all(Chunk)
  end

  # An edit that leaves the text alone has to reach the chunks, or the Doc would
  # be exported by every full pass from then on.
  test "once applied, a touched Doc is up to date", %{source: source} do
    apply_all = fn ->
      for row <- PendingChunks.drainable(source.id), do: {:ok, _} = FileIngest.apply(row)
    end

    drive([doc("a", %{"modifiedTime" => @old})])
    assert {:ok, _} = run(source)
    apply_all.()

    Repo.delete_all(SyncState)
    drive([doc("a")])
    assert {:ok, _} = run(source)
    assert [{:ok, %{embedded: 0}}] = apply_all.()
    assert exported() == ["a", "a"]

    Repo.delete_all(SyncState)
    assert {:ok, _} = run(source)
    assert exported() == []
  end
end
