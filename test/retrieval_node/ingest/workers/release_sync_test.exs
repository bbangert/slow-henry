defmodule RetrievalNode.Ingest.Workers.ReleaseSyncTest do
  # async: false — application env (token, Req.Test plug, mirror root), and owner
  # processes that share the SQL sandbox; real git.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.GitHub.Cooldown
  alias RetrievalNode.Ingest.{FileIngest, GitHubDocs, GitMirror, PendingChunks}
  alias RetrievalNode.Ingest.{Rechunk, SyncCursor}
  alias RetrievalNode.Ingest.Workers.{ReleaseSync, SyncScheduler}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @on %{"releases" => true}

  setup do
    root = Path.join(System.tmp_dir!(), "releases-#{System.unique_integer([:positive])}")
    options = [plug: {Req.Test, __MODULE__}]

    for {key, value} <- [
          github: [token: "test-token"],
          github_req_options: options,
          git_mirror_root: Path.join(root, "mirrors"),
          # The regexes find the secret of these tests, in a fraction of the time.
          gitleaks_cmd: "no-gitleaks"
        ] do
      prev = Application.get_env(:retrieval_node, key)
      Application.put_env(:retrieval_node, key, value)
      on_exit(fn -> Application.put_env(:retrieval_node, key, prev) end)
    end

    Cooldown.clear()

    on_exit(fn ->
      Cooldown.clear()
      File.rm_rf!(root)
    end)

    src = Path.join(root, "src")
    File.mkdir_p!(src)
    git!(src, ["init", "-q", "-b", "main"])
    git!(src, ["config", "user.email", "t@t"])
    git!(src, ["config", "user.name", "t"])
    %{src: src, source: source!("app", @on)}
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

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  # Commits, tags the last one if there is a tag, and returns it.
  defp commit!(src, messages, tag \\ nil) do
    for message <- messages, do: git!(src, ["commit", "-q", "--allow-empty", "-m", message])
    if tag, do: git!(src, ["tag", tag])
    git!(src, ["rev-parse", "HEAD"])
  end

  # Without the limits of a command line.
  defp commit_file!(src, message) do
    path = src <> "-message"
    File.write!(path, message)
    git!(src, ["commit", "-q", "--allow-empty", "--cleanup=verbatim", "-F", path])
  end

  # As `RepoSync` does.
  defp fetch!(src), do: {:ok, _} = GitMirror.ensure_mirror("app", "file://" <> src)

  defp release(id, tag, commit, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "RE_#{id}",
        "databaseId" => id,
        "tagName" => tag,
        "name" => nil,
        "description" => "Notes #{id}.",
        "url" => "https://github.com/acme/app/releases/tag/#{tag}",
        "isDraft" => false,
        "isPrerelease" => false,
        "publishedAt" => "2026-01-#{String.pad_leading("#{id}", 2, "0")}T00:00:00Z",
        "updatedAt" => "2026-02-01T00:00:00Z",
        "author" => %{"login" => "alice", "__typename" => "User"},
        "tagCommit" => commit && %{"oid" => commit}
      },
      extra
    )
  end

  # Lists the releases, the last created first, and reads them, only with the fields
  # asked for. Reports what is read.
  defp serve(releases, missing \\ []) do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"query" => query, "variables" => variables} = Jason.decode!(body)
      asked = &Map.filter(&1, fn {key, _} -> query =~ ~r/\b#{key}\b/ end)

      data =
        case variables do
          %{"ids" => ids} ->
            send(parent, {:read, ids})
            # The tag, and the url with it, may not be that of the list any more.
            refute query =~ "url"
            found = Enum.reject(releases, &(&1["id"] in missing))
            %{"nodes" => Enum.map(ids, &node(found, &1, asked))}

          %{"first" => first} ->
            assert query =~ "releases(" and query =~ "field: CREATED_AT, direction: DESC"
            from = String.to_integer(variables["after"] || "0")
            page = releases |> Enum.sort_by(& &1["databaseId"], :desc) |> Enum.slice(from, first)
            more? = from + first < length(releases)
            info = %{"hasNextPage" => more?, "endCursor" => "#{from + first}"}
            page = %{"nodes" => Enum.map(page, asked), "pageInfo" => info}
            %{"repository" => %{"releases" => page}}
        end

      Req.Test.json(conn, %{"data" => data})
    end)
  end

  # Lists them, and fails to read any.
  defp stub_reads_fail(releases) do
    info = %{"hasNextPage" => false, "endCursor" => nil}
    page = %{"nodes" => releases, "pageInfo" => info}

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      if body =~ "nodes(ids",
        do: Req.Test.json(conn, %{"errors" => [%{"message" => "Something broke"}]}),
        else: Req.Test.json(conn, %{"data" => %{"repository" => %{"releases" => page}}})
    end)
  end

  # A fetch leaves single files, a clone packs.
  defp remove_object!(sha) do
    {:ok, mirror} = GitMirror.mirror_path("app")
    <<directory::binary-size(2), file::binary>> = sha
    File.rm!(Path.join([mirror, "objects", directory, file]))
  end

  defp node(releases, id, asked) do
    release = Enum.find(releases, &(&1["id"] == id))
    release && asked.(release)
  end

  defp sync(source), do: perform_job(ReleaseSync, %{"source_id" => source.id})

  defp staged(source),
    do: Repo.all(from p in PendingChunk, where: p.source_id == ^source.id, order_by: p.id)

  # What was staged, now applied: each id and what came of it.
  defp changes(source) do
    for row <- staged(source) do
      same? = FileIngest.apply(row, []) == {:skipped, :unchanged}
      PendingChunks.delete_by_ids([row.id])
      {Path.basename(row.metadata["path"]), if(same?, do: "same", else: row.status)}
    end
  end

  defp texts(source), do: Map.new(staged(source), &{&1.metadata["release"], &1.raw_content})

  defp metadata(source), do: Enum.map(staged(source), & &1.metadata)

  defp chunks(source), do: Repo.all(from c in Chunk, where: c.source_id == ^source.id)

  test "stages each release with what it has since the one before", ctx do
    one = commit!(ctx.src, ["Start"], "v1.0")
    two = commit!(ctx.src, ["Add login (#3)", "Tidy"], "v2.0b1")
    git!(ctx.src, ["checkout", "-q", "-b", "fix"])
    commit!(ctx.src, ["work in progress"])
    git!(ctx.src, ["checkout", "-q", "main"])

    merge = [
      "merge",
      "-q",
      "--no-ff",
      "fix",
      "-m",
      "Merge pull request #4 from a/fix",
      "-m",
      "Fix"
    ]

    git!(ctx.src, merge)
    git!(ctx.src, ["tag", "-a", "v2.0", "-m", "annotated"])
    three = git!(ctx.src, ["rev-parse", "HEAD"])
    # A fix of 1.0, published last.
    git!(ctx.src, ["checkout", "-q", "-b", "old", "v1.0"])
    four = commit!(ctx.src, ["Backport (#5)"], "v1.1")
    fetch!(ctx.src)

    serve([
      release(1, "v1.0", one),
      release(2, "v2.0b1", two, %{"isPrerelease" => true, "author" => nil}),
      release(3, "v2.0", three, %{"name" => "Second", "description" => "New\r\n\r\nthings"}),
      release(4, "v1.1", four),
      release(5, "v3.0", nil, %{"isDraft" => true})
    ])

    assert :ok = sync(ctx.source)
    assert [_, last, _, _] = staged(ctx.source)

    assert last.raw_content == """
           # Second

           Release v2.0 of acme/app by @alice, published 2026-01-03
           The release before it: v1.0

           New

           things

           ## Pull requests

           - #4 Fix
           - #3 Add login

           ## Other commits

           - Tidy
           """

    assert %{"revision" => <<_::binary-size(16)>>} = last.metadata

    assert Map.delete(last.metadata, "revision") == %{
             "path" => ".git/releases/3",
             "name" => "Release v2.0",
             "release" => "v2.0",
             "url" => "https://github.com/acme/app/releases/tag/v2.0",
             "published_at" => "2026-01-03T00:00:00Z",
             "author" => "alice"
           }

    texts = texts(ctx.source)
    assert texts["v1.0"] =~ "published 2026-01-01\n\nNotes 1.\n\n## Other commits\n\n- Start\n"
    assert texts["v2.0b1"] =~ "# v2.0b1\n\nPre-release v2.0b1 of acme/app by @ghost"
    assert texts["v2.0b1"] =~ "before it: v1.0"
    assert texts["v1.1"] =~ "before it: v1.0\n\nNotes 4.\n\n## Pull requests\n\n- #5 Backport\n"
    refute texts["v1.1"] =~ "Other commits"
  end

  test "compares with every release it contains, not with others of its commit", ctx do
    start = commit!(ctx.src, ["Start"], "v1.0")
    two = commit!(ctx.src, ["In two (#1)"], "v2.0")
    git!(ctx.src, ["checkout", "-q", "-b", "old", "v1.0"])
    fix = commit!(ctx.src, ["Backport (#2)"], "v1.1")
    git!(ctx.src, ["checkout", "-q", "main"])
    git!(ctx.src, ~w(merge -q --no-ff old -m) ++ ["Merge old"])
    beta = commit!(ctx.src, ["In beta (#3)"], "v3.0b1")
    three = commit!(ctx.src, ["In three (#4)"], "a-v3.0")
    git!(ctx.src, ["tag", "b-v3.0"])
    next = commit!(ctx.src, ["In next (#5)"], "v4.0b1")
    fetch!(ctx.src)
    pre = %{"isPrerelease" => true}
    last = "#{Date.utc_today()}T00:00:00Z"

    serve([
      release(1, "v1.0", start),
      release(2, "v2.0", two),
      # Published after 2.0, which it doesn't contain.
      release(3, "v1.1", fix),
      release(4, "v3.0b1", beta, pre),
      release(5, "a-v3.0", three),
      release(6, "b-v3.0", three, %{"publishedAt" => last}),
      release(7, "v4.0b1", next, Map.put(pre, "publishedAt", last))
    ])

    # The releases too old to be indexed count as well.
    for config <- [@on, Map.put(@on, "max_age", "1w")] do
      source = configure!(ctx.source, config)
      GitHubDocs.rechunk!(source, "releases")
      assert :ok = sync(source)
      texts = texts(source)

      assert texts["v4.0b1"] =~
               "before it: b-v3.0\n\nNotes 7.\n\n## Pull requests\n\n- #5 In next\n"

      refute texts["v4.0b1"] =~ "In three"
      assert texts["b-v3.0"] =~ "before it: v1.1\n"
      for pull <- ["#3 In beta", "#4 In three"], do: assert(texts["b-v3.0"] =~ pull)
      for shipped <- ["Start", "#1", "#2"], do: refute(texts["b-v3.0"] =~ shipped)
      if config == @on, do: assert(texts["a-v3.0"] =~ "#4 In three")

      assert [%{"prerelease" => true}] =
               for(%{"release" => "v4.0b1"} = m <- metadata(source), do: m)

      Repo.delete_all(PendingChunk)
    end
  end

  test "what leaves nothing behind doesn't keep the others out", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    serve(for n <- 1..250, do: release(n, "v#{n}", commit, %{"publishedAt" => "2026-01-01"}))
    assert {:snooze, _} = sync(ctx.source)
    assert SyncCursor.get(ctx.source.id, "releases") == %{"pass" => %{"after" => 11}}
    # As if the scrubber had refused them all.
    Repo.delete_all(PendingChunk)
    assert :ok = sync(ctx.source)
    assert length(staged(ctx.source)) == 10
    assert SyncCursor.get(ctx.source.id, "releases") == %{}
  end

  for mode <- ~w(pass rechunk) do
    test "one that always fails keeps no other out of a #{mode}", ctx do
      commit!(ctx.src, ["Start"])
      fetch!(ctx.src)
      middle = commit!(ctx.src, ["Middle"])
      bad = commit!(ctx.src, ["Bad"], "v8")
      git!(ctx.src, ["checkout", "-q", "--orphan", "other"])
      good = commit!(ctx.src, ["Good"], "good")
      fetch!(ctx.src)
      remove_object!(middle)
      releases = for n <- 1..9, do: release(n, "v#{n}", if(n == 8, do: bad, else: good))

      # It is the next one of a run that was stopped.
      SyncCursor.put!(ctx.source.id, %{"releases" => %{unquote(mode) => %{"after" => 9}}})
      serve(releases, ["RE_7"])
      log = capture_log(fn -> assert {:error, _} = sync(ctx.source) end)
      assert log =~ "release 8 skipped: {:git, " and log =~ "release 7 skipped: :item_missing"
      staged = for row <- staged(ctx.source), do: {row.metadata["release"], row.force}
      assert staged == for(n <- 6..1//-1, do: {"v#{n}", unquote(mode == "rechunk")})
      left = if unquote(mode) == "rechunk", do: %{"force" => [8, 7]}, else: %{}
      assert SyncCursor.get(ctx.source.id, "releases") == left

      # Published since: in a batch with the one that fails.
      Repo.delete_all(PendingChunk)
      serve([release(21, "v21", good) | releases])
      capture_log(fn -> assert {:error, {:git, _, _}} = sync(ctx.source) end)
      assert ["v21", "v9", "v7" | _] = for(row <- staged(ctx.source), do: row.metadata["release"])
    end
  end

  test "a run that continues another fails for what that one skipped", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    releases = for n <- 1..250, do: release(n, "v#{n}", commit)
    serve(releases, ["RE_250"])
    capture_log(fn -> assert {:snooze, _} = sync(ctx.source) end)
    assert {:error, :releases_skipped} = sync(ctx.source)
    assert length(staged(ctx.source)) == 249

    # The next try has only that one to do.
    serve(releases)
    assert :ok = sync(ctx.source)
    assert length(staged(ctx.source)) == 250
    assert SyncCursor.get(ctx.source.id, "releases") == %{}
  end

  test "a mirror with tags only will do", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    {:ok, mirror} = GitMirror.mirror_path("app")

    for ref <- String.split(git!(mirror, ["for-each-ref", "--format=%(refname)", "refs/heads"])),
        do: git!(mirror, ["update-ref", "-d", ref])

    assert {:error, _} = GitMirror.head_sha("app")
    serve([release(1, "v1", commit)])
    assert :ok = sync(ctx.source)
    assert texts(ctx.source)["v1"] =~ "- Start"
  end

  test "a re-chunk that leaves an unchanged one does it once it can", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    releases = for n <- 1..3, do: release(n, "v#{n}", commit)
    serve(releases)
    assert :ok = sync(ctx.source)
    changes(ctx.source)

    GitHubDocs.rechunk!(ctx.source, "releases")
    serve(releases, ["RE_2", "RE_1"])

    for forced <- [["v3"], []] do
      capture_log(fn -> assert {:error, :item_missing} = sync(ctx.source) end)

      assert forced ==
               for(%{force: true} = row <- staged(ctx.source), do: row.metadata["release"])

      Repo.delete_all(PendingChunk)
    end

    # One of them is no longer listed.
    serve(tl(releases))
    assert :ok = sync(ctx.source)

    assert [%{status: "deleted"}, %{force: true, metadata: %{"release" => "v2"}}] =
             staged(ctx.source)

    assert SyncCursor.get(ctx.source.id, "releases") == %{}
    Repo.delete_all(where(PendingChunk, status: "raw"))
    assert :ok = sync(ctx.source)
    refute Enum.any?(staged(ctx.source), &(&1.status == "raw"))
  end

  test "a pass that GitHub stops begins again, a re-chunk goes on", ctx do
    commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)

    for {position, left} <-
          [{%{"pass" => %{"after" => 9}}, %{}}] ++
            [{%{"rechunk" => %{"after" => 9}}, %{"rechunk" => %{"after" => 9}}}] do
      SyncCursor.put!(ctx.source.id, %{"releases" => position})
      listed = [release(8, "v8", nil)]
      stub_reads_fail(listed)
      assert {:error, {:github, "Something broke"}} = sync(ctx.source)
      assert SyncCursor.get(ctx.source.id, "releases") == left
    end
  end

  test "a re-chunk during a pass stages every one", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    serve(for n <- 1..5, do: release(n, "v#{n}", commit))
    SyncCursor.put!(ctx.source.id, %{"releases" => %{"pass" => %{"after" => 3}}})
    GitHubDocs.rechunk!(ctx.source, "releases")
    assert :ok = sync(ctx.source)
    forced = for %{force: true} = row <- staged(ctx.source), do: row.metadata["release"]
    assert forced == ~w(v5 v4 v3 v2 v1)
    assert SyncCursor.get(ctx.source.id, "releases") == %{}
  end

  test "long notes are kept whole, and what has no room is counted", ctx do
    commit = commit!(ctx.src, for(n <- 1..50, do: "commit #{n}"), "v1")
    fetch!(ctx.src)
    # Room for a few lines of about 12 bytes.
    notes = String.duplicate("x", 256 * 1024 - 400)
    serve([release(1, "v1", commit, %{"description" => notes})])
    assert :ok = sync(ctx.source)
    assert [%{raw_content: text}] = staged(ctx.source)
    assert byte_size(text) <= 256 * 1024 and text =~ notes
    listed = length(Regex.scan(~r/^- commit/m, text))
    assert listed in 1..20
    assert text =~ "There are at least #{50 - listed} more.\n"
  end

  test "one that is back before its deletion is applied stays", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    serve([release(1, "v1", commit)])
    assert :ok = sync(ctx.source)
    changes(ctx.source)

    serve([])
    assert :ok = sync(ctx.source)
    serve([release(1, "v1", commit)])
    assert :ok = sync(ctx.source)
    assert changes(ctx.source) == [{"1", "deleted"}, {"1", "raw"}]
    assert [_ | _] = chunks(ctx.source)
  end

  test "knows the releases before it also when their tags aren't fetched yet", ctx do
    one = commit!(ctx.src, ["Shipped (#1)"])
    two = commit!(ctx.src, ["New (#2)"])
    git!(ctx.src, ["checkout", "-q", "-b", "other", one])
    side = commit!(ctx.src, ["Elsewhere"])
    fetch!(ctx.src)
    # Not fetched at all.
    later = commit!(ctx.src, ["Later"])

    serve(
      [release(1, "v1", one), release(2, "side", side), release(3, "later", later)] ++
        [release(4, "v2", two)]
    )

    assert :ok = sync(ctx.source)
    text = texts(ctx.source)["v2"]
    assert text =~ "before it: v1\n\nNotes 4.\n\n## Pull requests\n\n- #2 New\n"
    refute text =~ "Shipped"
  end

  test "knows them also when a fetch removes or adds their tags meanwhile", ctx do
    one = commit!(ctx.src, ["Shipped (#1)"], "v1")
    two = commit!(ctx.src, ["New (#2)"], "v2")
    fetch!(ctx.src)
    git = System.find_executable("git")
    bin = ctx.src <> "-bin"
    File.mkdir_p!(bin)
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    {:ok, mirror} = GitMirror.mirror_path("app")

    # Just before git is asked which tags are merged, or just after.
    for {first, last} <- [{"tag -d v1", ":"}, {":", "tag v1 #{one}"}] do
      run = &if(&1 == ":", do: ":", else: "#{git} --git-dir #{mirror} #{&1} >/dev/null 2>&1")

      File.write!(Path.join(bin, "git"), """
      #!/bin/sh
      case "$*" in
        *--merged=#{two}*) #{run.(first)}; #{git} "$@"; code=$?; #{run.(last)}; exit $code ;;
      esac
      exec #{git} "$@"
      """)

      File.chmod!(Path.join(bin, "git"), 0o700)
      System.put_env("PATH", bin <> ":" <> path)
      assert {:ok, contained} = GitMirror.contained("app", two, [one])
      assert one in contained
      System.put_env("PATH", path)
    end
  end

  test "doesn't stage again what the owner gave up on, until it changes", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    serve([release(1, "v1", commit)])
    assert :ok = sync(ctx.source)
    changes(ctx.source)

    for {day, count} <- [{"02", 1}, {"03", 2}] do
      edit = %{"updatedAt" => "2026-03-#{day}T00:00:00Z", "description" => "On #{day}"}
      serve([release(1, "v1", commit, edit)])
      assert :ok = sync(ctx.source)
      Repo.update_all(PendingChunk, set: [raw_content: nil])
      assert :ok = sync(ctx.source)
      assert length(staged(ctx.source)) == count
    end
  end

  test "changes nothing when GitHub or git fails", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    serve([release(1, "v1", commit)])
    prev = Application.get_env(:retrieval_node, :git_network_timeout_ms)
    Application.put_env(:retrieval_node, :git_network_timeout_ms, 0)
    assert {:error, :git_timeout} = sync(ctx.source)
    Application.delete_env(:retrieval_node, :git_network_timeout_ms)
    if prev, do: Application.put_env(:retrieval_node, :git_network_timeout_ms, prev)

    Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"data" => %{"repository" => nil}}))
    assert {:error, {:github_access, _}} = sync(ctx.source)
    assert staged(ctx.source) == []
  end

  test "reads only what changed, and removes what is gone or too old", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    now = "#{Date.utc_today()}T00:00:00Z"
    releases = [release(1, "v1", commit), release(2, "v2", commit, %{"publishedAt" => now})]
    serve(releases)
    assert :ok = sync(ctx.source)
    assert changes(ctx.source) == [{"2", "raw"}, {"1", "raw"}]
    assert_received {:read, ["RE_2", "RE_1"]}

    assert :ok = sync(ctx.source)
    assert staged(ctx.source) == []
    refute_received {:read, _}

    edited = release(1, "v1", commit, %{"updatedAt" => now, "description" => "Edited."})
    serve(List.replace_at(releases, 0, edited))
    assert :ok = sync(ctx.source)
    assert changes(ctx.source) == [{"1", "raw"}]
    assert_received {:read, ["RE_1"]}
    assert Enum.any?(chunks(ctx.source), &(&1.content =~ "Edited."))

    source = configure!(ctx.source, Map.put(@on, "max_age", "1w"))
    assert :ok = sync(source)
    assert changes(source) == [{"1", "deleted"}]

    serve([])
    assert :ok = sync(source)
    assert changes(source) == [{"2", "deleted"}]
    assert chunks(source) == []
  end

  test "one the mirror doesn't have yet is completed later, and read only then", ctx do
    commit!(ctx.src, ["Start"])
    serve([release(1, "v1", String.duplicate("a", 40)), release(2, "gone", nil)])

    # No mirror at all: nothing is indexed by halves.
    assert {:error, :no_mirror} = sync(ctx.source)
    assert staged(ctx.source) == []

    fetch!(ctx.src)
    commit = commit!(ctx.src, ["New (#7)"], "v1")
    serve([release(1, "v1", commit), release(2, "gone", nil)])
    assert :ok = sync(ctx.source)
    assert_received {:read, ["RE_2", "RE_1"]}
    refute texts(ctx.source)["v1"] =~ "New"
    assert changes(ctx.source) == [{"2", "raw"}, {"1", "raw"}]

    assert :ok = sync(ctx.source)
    refute_received {:read, _}

    fetch!(ctx.src)
    assert :ok = sync(ctx.source)
    assert_received {:read, ["RE_1"]}
    assert texts(ctx.source)["v1"] =~ "- #7 New\n"
  end

  test "a run is bounded and the next one continues, also for a re-chunk", ctx do
    commit = commit!(ctx.src, ["Start"], "v1")
    fetch!(ctx.src)
    old = %{"publishedAt" => "2026-01-01T00:00:00Z"}
    serve(for n <- 1..250, do: release(n, "v#{n}", commit, old))

    assert ReleaseSync.timeout(%Oban.Job{}) < :timer.minutes(20)
    assert {:snooze, _} = sync(ctx.source)
    assert length(staged(ctx.source)) == 240
    assert :ok = sync(ctx.source)
    ids = Enum.map(staged(ctx.source), &(&1.metadata["path"] |> Path.basename()))
    assert ids == for(n <- 250..1//-1, do: "#{n}")

    Repo.delete_all(PendingChunk)
    args = %{"source_id" => ctx.source.id, "rechunk" => true}
    assert {:snooze, _} = ReleaseSync.perform(Oban.insert!(ReleaseSync.new(args)))
    assert SyncCursor.get(ctx.source.id, "releases") == %{"rechunk" => %{"after" => 11}}
    assert :ok = sync(ctx.source)
    forced = for %{force: true} = row <- staged(ctx.source), do: row.metadata["path"]
    assert forced == for(n <- 250..1//-1, do: ".git/releases/#{n}")
    assert SyncCursor.get(ctx.source.id, "releases") == %{}
  end

  test "lists at most 300 changes, pull requests first, whatever their encoding", ctx do
    commits = for n <- 1..200, do: "commit #{n}"
    commit!(ctx.src, commits ++ for(n <- 1..150, do: "Change #{n} (##{n})"))
    commit_file!(ctx.src, ["latin ", 0xE9, " (#999)"])
    commit = git!(ctx.src, ["rev-parse", "HEAD"])
    git!(ctx.src, ["tag", "v1"])
    fetch!(ctx.src)
    serve([release(1, "v1", commit, %{"description" => nil})])
    assert :ok = sync(ctx.source)
    assert [%{raw_content: text}] = staged(ctx.source)
    assert String.valid?(text) and text =~ "- #999 latin "
    assert length(Regex.scan(~r/^- #\d+ /m, text)) == 151
    assert length(Regex.scan(~r/^- commit/m, text)) == 149
    assert text =~ "- commit 200\n"
    assert text =~ "\n\nThere are at least 51 more.\n"
  end

  test "a commit message can hold anything, and any amount of it", ctx do
    commit!(ctx.src, ["Start"], "v1")
    forged = "Real\n\nbody \x1eForged change (#999)\x1ftext\x1f"
    huge = String.duplicate("word ", 20_000) <> "(#8)\n\n" <> String.duplicate("line\n", 20_000)
    merge = "Merge pull request #9 from a/b\n\nTitle\nmore"
    for message <- [forged, huge, merge], do: commit_file!(ctx.src, message)
    commit = git!(ctx.src, ["rev-parse", "HEAD"])
    fetch!(ctx.src)

    assert {:ok, [merge, huge, forged, start]} = GitMirror.log("app", commit, [], 10)
    assert merge == %{subject: "Merge pull request #9 from a/b", body: "Title\nmore"}
    assert huge.subject =~ ~r/^word .*\(#8\)$/
    assert String.length(huge.subject) <= 1000
    assert forged.subject == "Real" and forged.body =~ "Forged change"
    assert start == %{subject: "Start", body: ""}

    # One whose history can't be read has its notes, and doesn't stop the others.
    one = git!(ctx.src, ["rev-parse", "v1"])
    commit_file!(ctx.src, "Bomb\n\na" <> String.duplicate("\n", 25_000_000) <> "b")
    bomb = git!(ctx.src, ["rev-parse", "HEAD"])
    git!(ctx.src, ["tag", "v2"])
    fetch!(ctx.src)
    assert {:error, :output_too_large} = GitMirror.log("app", bomb, [], 10)
    serve([release(1, "v1", one), release(2, "v2", bomb)])
    assert :ok = sync(ctx.source)
    assert %{"v1" => complete, "v2" => notes} = texts(ctx.source)
    assert complete =~ "- Start" and notes =~ "Notes 2." and not (notes =~ "##")
    assert :ok = sync(ctx.source)
    assert length(staged(ctx.source)) == 2
  end

  test "a damaged mirror fails the sync, and leaves the document as it was", ctx do
    commit!(ctx.src, ["Start"])
    # A clone has packs, a fetch single files.
    fetch!(ctx.src)
    middle = commit!(ctx.src, ["Middle"])
    commit!(ctx.src, ["Next"])
    key = "AKIA1234567890ABCDEF"
    commit = commit!(ctx.src, ["End #{key}"], "v1")
    fetch!(ctx.src)
    serve([release(1, "v1", commit)])
    assert :ok = sync(ctx.source)
    changes(ctx.source)

    remove_object!(middle)
    serve([release(1, "v1", commit, %{"updatedAt" => "2026-03-01T00:00:00Z"})])
    # git prints the messages it has before it fails. The error is logged and kept.
    log =
      capture_log(fn ->
        assert {:error, {:git, _, "git log failed (output withheld)"}} = sync(ctx.source)
      end)

    assert log =~ "git log failed" and not (log =~ key)
    assert staged(ctx.source) == []
  end

  test "nothing of a secret in a tag, a name, the notes or a commit is indexed", ctx do
    key = "AKIA1234567890ABCDEF"
    commit = commit!(ctx.src, ["Use #{key} (#1)"], key)
    fetch!(ctx.src)
    secret = release(1, key, commit, %{"name" => key, "description" => "It is #{key}"})
    serve([secret, release(2, "v2", commit)])
    assert :ok = sync(ctx.source)
    assert [%{"name" => "Release v2"}, hidden] = metadata(ctx.source)
    assert %{"name" => "Release", "release" => "[REDACTED]"} = hidden
    refute is_map_key(hidden, "url")
    assert changes(ctx.source) == [{"2", "raw"}, {"1", "raw"}]
    chunks = chunks(ctx.source)
    assert Enum.any?(chunks, &(&1.metadata["path"] == ".git/releases/1"))
    refute inspect(chunks, limit: :infinity, printable_limit: :infinity) =~ key
  end

  test "the option decides which sources are synced; turned off, they are removed", ctx do
    off = source!("off", %{"issues" => true})
    row = GitHubDocs.row(ctx.source, "releases", 1, "text", %{"name" => "Release v1"})
    {:ok, _} = PendingChunks.insert_raw_all([row])
    SyncCursor.put!(ctx.source.id, %{"releases" => %{}})

    queued = fn ->
      ids = for job <- all_enqueued(worker: ReleaseSync), do: job.args["source_id"]
      Repo.delete_all(Oban.Job)
      ids
    end

    for config <- [@on, %{}] do
      source = configure!(ctx.source, config)
      assert :ok = perform_job(SyncScheduler, %{"kind" => "git_releases"})
      assert queued.() == [source.id]
      for source <- [source, off], do: {:ok, %{}} = Inventory.enqueue_sync(source)
      assert queued.() == [source.id]
      assert {:ok, _} = Rechunk.run()
      assert queued.() == [source.id]
    end

    # No stub: GitHub is not asked.
    assert :ok = sync(ctx.source)
    assert [_, %{status: "deleted"}] = staged(ctx.source)
  end
end
