defmodule RetrievalNode.Ingest.Workers.RepoSyncTest do
  # async: false — mutates :git_mirror_root; shares the SQL sandbox with the
  # (manual-mode) Oban instance the application tree starts; real git.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Ingest.{GitHubDocs, GitMirror, PendingChunks, SourceOwner, SyncCursor}
  alias RetrievalNode.Ingest.Workers.RepoSync
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source, SyncState}

  setup do
    root = Path.join(System.tmp_dir!(), "reposync-#{System.unique_integer([:positive])}")
    prev = Application.get_env(:retrieval_node, :git_mirror_root)
    Application.put_env(:retrieval_node, :git_mirror_root, Path.join(root, "mirrors"))

    on_exit(fn ->
      Application.put_env(:retrieval_node, :git_mirror_root, prev)
      File.rm_rf(root)
    end)

    src = Path.join(root, "src")
    File.mkdir_p!(src)
    git!(src, ["init", "-q"])
    git!(src, ["config", "user.email", "t@t"])
    git!(src, ["config", "user.name", "t"])

    source =
      Repo.insert!(%Source{
        source_type: :git_repo,
        name: "acme/app",
        identifier: "file://" <> src,
        config: %{}
      })

    %{src: src, source: source}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  defp commit(src, files) do
    Enum.each(files, fn {path, content} -> File.write!(Path.join(src, path), content) end)
    git!(src, ["add", "-A"])
    git!(src, ["commit", "-qm", "c"])
  end

  test "first sync stages a raw row per file, advances the watermark", ctx do
    commit(ctx.src, [{"a.py", "def a(): pass\n"}, {"b.py", "def b(): pass\n"}])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")

    assert Enum.sort(Enum.map(raws, & &1.natural_key)) ==
             ["repo:#{ctx.source.id}:a.py", "repo:#{ctx.source.id}:b.py"]

    assert Enum.all?(raws, &(&1.lang == "python" and &1.source_id == ctx.source.id))

    # watermark advanced to HEAD
    head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor["last_sha"] == head
  end

  describe "exclude" do
    @tree [
      {"app/core.py", "core = 1\n"},
      {"app/parts/cloud/api.py", "api = 1\n"},
      {"app/parts/hue/light.py", "light = 1\n"}
    ]
    @exclude ["app/parts/*", "!app/parts/cloud"]

    defp commit_tree(src, files) do
      for {path, _} <- files, do: src |> Path.join(Path.dirname(path)) |> File.mkdir_p!()
      commit(src, files)
    end

    defp exclude!(source, patterns),
      do: source |> Ecto.Changeset.change(config: %{"exclude" => patterns}) |> Repo.update!()

    # `[{status, path}]` of what one sync stages.
    defp sync_staged(source, args \\ %{}) do
      Repo.delete_all(PendingChunk)
      assert :ok = perform_job(RepoSync, Map.put(args, "source_id", source.id))

      Repo.all(from p in PendingChunk, select: {p.status, fragment("?->>'path'", p.metadata)})
      |> Enum.sort()
    end

    test "excluded paths are not staged, on a first sync or a later one", ctx do
      exclude!(ctx.source, @exclude)
      commit_tree(ctx.src, @tree)

      assert sync_staged(ctx.source) == [
               {"raw", "app/core.py"},
               {"raw", "app/parts/cloud/api.py"}
             ]

      commit_tree(ctx.src, [{"app/parts/hue/light.py", "light = 2\n"}])
      assert sync_staged(ctx.source) == []
    end

    test "changing it updates the index with no new commit, once", ctx do
      commit_tree(ctx.src, @tree)
      assert length(sync_staged(ctx.source)) == 3

      exclude!(ctx.source, @exclude)
      assert sync_staged(ctx.source) == [{"deleted", "app/parts/hue/light.py"}]
      assert sync_staged(ctx.source) == []

      exclude!(ctx.source, ["app/core.py"])

      assert sync_staged(ctx.source) == [
               {"deleted", "app/core.py"},
               {"raw", "app/parts/hue/light.py"}
             ]

      exclude!(ctx.source, [])
      assert sync_staged(ctx.source) == [{"raw", "app/core.py"}]
    end

    test "changing it along with commits: each path ends up where it belongs", ctx do
      commit_tree(ctx.src, @tree ++ [{"app/parts/old.py", "old = 1\n"}])
      sync_staged(ctx.source)

      exclude!(ctx.source, @exclude)
      File.rm!(Path.join(ctx.src, "app/parts/old.py"))

      commit_tree(ctx.src, [
        {"app/parts/hue/light.py", "light = 2\n"},
        {"app/parts/hue/new.py", "new = 1\n"},
        {"app/core.py", "core = 2\n"}
      ])

      assert sync_staged(ctx.source) == [
               {"deleted", "app/parts/hue/light.py"},
               # Never indexed: its deletion finds nothing.
               {"deleted", "app/parts/hue/new.py"},
               {"deleted", "app/parts/old.py"},
               {"raw", "app/core.py"}
             ]
    end

    @odd [
      "café.md",
      "日本/メモ.py",
      "tab\there.md",
      "a \"quote\".md",
      "back\\slash.md",
      "new\nline.md",
      "end\""
    ]

    test "names that git quotes are staged, changed and deleted like others", ctx do
      commit_tree(ctx.src, for(path <- ["plain.md" | @odd], do: {path, "one\n"}))
      assert sync_staged(ctx.source) == Enum.sort(for p <- ["plain.md" | @odd], do: {"raw", p})

      assert Repo.get_by!(PendingChunk, natural_key: "repo:#{ctx.source.id}:café.md").raw_content ==
               "one\n"

      commit(ctx.src, [{"café.md", "two\n"}])
      assert sync_staged(ctx.source) == [{"raw", "café.md"}]
      git!(ctx.src, ["mv", "café.md", "thé.md"])
      git!(ctx.src, ["rm", "-q", "日本/メモ.py"])
      git!(ctx.src, ["commit", "-qm", "c"])

      assert sync_staged(ctx.source) ==
               [{"deleted", "café.md"}, {"deleted", "日本/メモ.py"}, {"raw", "thé.md"}]
    end

    test "a source synced before they were gets them with no new commit, once", ctx do
      exclude!(ctx.source, ["日本"])
      commit_tree(ctx.src, for(path <- ["plain.md" | @odd], do: {path, "one\n"}))
      head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
      SyncCursor.put!(ctx.source.id, %{"last_sha" => head, "exclude" => ["日本"]})

      assert sync_staged(ctx.source) ==
               Enum.sort(for p <- @odd, p != "日本/メモ.py", do: {"raw", p})

      assert sync_staged(ctx.source) == []
    end

    test "they come along with commits and a change of exclude", ctx do
      commit_tree(ctx.src, for(path <- ["plain.md" | @odd], do: {path, "one\n"}))
      head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
      SyncCursor.put!(ctx.source.id, %{"last_sha" => head, "exclude" => ["日本"]})
      exclude!(ctx.source, ["*.md", "end*", "!café.md"])
      commit(ctx.src, [{"café.md", "two\n"}])

      assert sync_staged(ctx.source) ==
               [{"deleted", "plain.md"}, {"raw", "café.md"}, {"raw", "日本/メモ.py"}]
    end

    test "a warning that git prints first hides no file", ctx do
      commit(ctx.src, [{"a.md", "one\n"}, {"café.md", "one\n"}])
      assert length(sync_staged(ctx.source)) == 2
      {:ok, mirror} = GitMirror.mirror_path("acme/app")
      File.write!(Path.join(mirror, "objects/info/alternates"), "/nonexistent/objects\n")
      assert git!(mirror, ["ls-tree", "-r", "HEAD"]) =~ ~r/\Aerror: /

      commit(ctx.src, [{"a.md", "two\n"}])
      assert sync_staged(ctx.source) == [{"raw", "a.md"}]
      assert sync_staged(ctx.source, %{"full" => true}) == [{"raw", "a.md"}, {"raw", "café.md"}]
    end

    test "a name that is not UTF-8 is left out, and the others are not", ctx do
      commit(ctx.src, [{"a.md", "one\n"}, {"b.md", "two\n"}])
      assert length(sync_staged(ctx.source)) == 2
      latin = <<"caf", 0xE9, ".md">>
      # Renamed to it: the old name goes.
      File.rename!(Path.join(ctx.src, "a.md"), Path.join(ctx.src, latin))
      commit(ctx.src, [{"b.md", "three\n"}])

      log =
        capture_log(fn ->
          assert sync_staged(ctx.source) == [{"deleted", "a.md"}, {"raw", "b.md"}]
          assert [{"raw", "b.md"}] = sync_staged(ctx.source, %{"full" => true})
        end)

      assert log =~ "not UTF-8"
    end

    test "a rename across the boundary, and a path both modified and re-included", ctx do
      exclude!(ctx.source, @exclude)
      commit_tree(ctx.src, @tree)
      sync_staged(ctx.source)

      git!(ctx.src, ["mv", "app/core.py", "app/parts/hue/core.py"])
      commit(ctx.src, [])
      assert sync_staged(ctx.source) == [{"deleted", "app/core.py"}]

      git!(ctx.src, ["mv", "app/parts/hue/core.py", "app/core.py"])
      commit(ctx.src, [])

      assert sync_staged(ctx.source) == [
               {"deleted", "app/parts/hue/core.py"},
               {"raw", "app/core.py"}
             ]

      exclude!(ctx.source, [])
      commit_tree(ctx.src, [{"app/parts/hue/light.py", "light = 2\n"}])

      assert sync_staged(ctx.source) == [{"raw", "app/parts/hue/light.py"}]
    end

    test "a full sync stages no excluded path and reconciles those still indexed", ctx do
      commit_tree(ctx.src, @tree)
      sync_staged(ctx.source)

      Repo.insert!(%Chunk{
        source_id: ctx.source.id,
        source_type: :git_repo,
        chunk_key: "k1",
        content_hash: "h",
        content: "light = 1",
        context_breadcrumb: "app/parts/hue/light.py",
        metadata: %{"path" => "app/parts/hue/light.py"}
      })

      exclude!(ctx.source, @exclude)

      assert sync_staged(ctx.source, %{"full" => true}) == [
               {"deleted", "app/parts/hue/light.py"},
               {"raw", "app/core.py"},
               {"raw", "app/parts/cloud/api.py"}
             ]

      # The cursor knows the new patterns: nothing is left to do.
      assert sync_staged(ctx.source) == []
    end
  end

  test "stages a language for docs and config files, none for unknown code", ctx do
    expected = %{
      "README.md" => "markdown",
      "Guide.MDX" => "markdown",
      "README" => "markdown",
      "LICENSE" => "text",
      "AUTHORS" => "text",
      "notes.txt" => "text",
      "guide.rst" => "text",
      "guide.adoc" => "text",
      "deploy.yml" => "yaml",
      "package.json" => "json",
      "main.tf" => "terraform",
      "setup.cfg" => "ini",
      "Dockerfile" => "dockerfile",
      "Dockerfile.prod" => "dockerfile",
      "Dockerfile.py" => "python",
      ".gitignore" => "ignore",
      ".eslintrc.json" => "json",
      "CMakeLists.txt" => nil,
      "app.ex" => "elixir",
      "main.c" => nil,
      "Makefile" => nil
    }

    commit(ctx.src, Enum.map(expected, fn {path, _} -> {path, "x\n"} end))
    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    langs =
      Repo.all(from p in PendingChunk, where: p.status == "raw", select: {p.metadata, p.lang})
      |> Map.new(fn {metadata, lang} -> {metadata["path"], lang} end)

    assert langs == expected
  end

  for {label, attrs} <- [inactive: %{active: false}, denied: %{policy: :deny}] do
    test "a #{label} source is cancelled before any work", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}])

      ctx.source |> Ecto.Changeset.change(unquote(Macro.escape(attrs))) |> Repo.update!()

      assert {:cancel, :ineligible} = perform_job(RepoSync, %{"source_id" => ctx.source.id})

      refute Repo.get_by(SyncState, source_id: ctx.source.id)
      assert Repo.all(PendingChunk) == []
      refute File.exists?(Application.get_env(:retrieval_node, :git_mirror_root))
    end
  end

  test "an unchanged repo is a no-op on the second sync but still refreshes last_synced_at",
       ctx do
    commit(ctx.src, [{"a.py", "x\n"}])
    perform_job(RepoSync, %{"source_id" => ctx.source.id})
    Repo.delete_all(PendingChunk)

    # Backdate last_synced_at so the no-change path's refresh is observable.
    stale = DateTime.add(DateTime.utc_now(), -3600)

    Repo.update_all(from(s in SyncState, where: s.source_id == ^ctx.source.id),
      set: [last_synced_at: stale]
    )

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
    assert Repo.aggregate(PendingChunk, :count, :id) == 0

    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert DateTime.compare(state.last_synced_at, stale) == :gt
  end

  test "a deleted file stages a deletion entry — chunks are untouched here, that's the owner's job",
       ctx do
    commit(ctx.src, [{"gone.py", "def g(): pass\n"}])
    perform_job(RepoSync, %{"source_id" => ctx.source.id})
    Repo.delete_all(PendingChunk)

    # Simulate the chunk already having been indexed for gone.py by an owner.
    Repo.insert!(%Chunk{
      source_id: ctx.source.id,
      source_type: :git_repo,
      chunk_key: "k1",
      content_hash: "h",
      content: "def g(): pass",
      context_breadcrumb: "gone.py",
      metadata: %{"path" => "gone.py"}
    })

    File.rm!(Path.join(ctx.src, "gone.py"))
    File.write!(Path.join(ctx.src, "keep.py"), "def k(): pass\n")
    git!(ctx.src, ["add", "-A"])
    git!(ctx.src, ["commit", "-qm", "rm"])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    # RepoSync only appends to the mailbox — it never deletes a chunks row
    # itself (Ingest.SourceOwner does, when it applies this entry).
    assert Repo.aggregate(from(c in Chunk, where: c.chunk_key == "k1"), :count, :id) == 1

    deletion =
      Repo.one!(from p in PendingChunk, where: p.natural_key == ^"repo:#{ctx.source.id}:gone.py")

    assert deletion.status == "deleted"
    assert deletion.metadata == %{"path" => "gone.py"}

    added =
      Repo.one!(from p in PendingChunk, where: p.natural_key == ^"repo:#{ctx.source.id}:keep.py")

    assert added.status == "raw"

    head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor["last_sha"] == head
  end

  test "a modified file is re-enqueued, NOT treated as a deletion", ctx do
    commit(ctx.src, [{"mod.py", "def m(): pass\n"}])
    perform_job(RepoSync, %{"source_id" => ctx.source.id})

    # a permanent chunk already exists for mod.py
    Repo.insert!(%Chunk{
      source_id: ctx.source.id,
      source_type: :git_repo,
      chunk_key: "mk1",
      content_hash: "h",
      content: "def m(): pass",
      context_breadcrumb: "mod.py",
      metadata: %{"path" => "mod.py"}
    })

    Repo.delete_all(PendingChunk)
    commit(ctx.src, [{"mod.py", "def m(): return 42\n"}])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    # modification is NOT a deletion — the existing chunk survives (it'll be
    # upserted by the owner), and a fresh raw row is staged for re-chunking
    assert Repo.aggregate(from(c in Chunk, where: c.chunk_key == "mk1"), :count, :id) == 1
    raw = Repo.one!(from p in PendingChunk, where: p.status == "raw")
    assert raw.natural_key == "repo:#{ctx.source.id}:mod.py"
    assert raw.raw_content =~ "return 42"
  end

  test "a repo with a binary file skips it — text file still staged, job still completes", ctx do
    # Reproduces the real bug: a tracked binary (e.g. favicon.ico) must not crash
    # the whole sync job by way of an invalid-UTF-8 insert into the text column.
    File.write!(Path.join(ctx.src, "favicon.ico"), <<0, 255, 216, 0>>)
    commit(ctx.src, [{"app.py", "def a(): pass\n"}])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")
    assert Enum.map(raws, & &1.natural_key) == ["repo:#{ctx.source.id}:app.py"]

    # The binary file itself was never staged as content — RepoSync's own
    # binary_content?/1 check on the added file staged it as a deletion entry
    # instead (see the dedicated binary-transition test below for a file that
    # STARTS text and turns binary, where that distinction actually matters).
    deletion =
      Repo.one!(
        from p in PendingChunk, where: p.natural_key == ^"repo:#{ctx.source.id}:favicon.ico"
      )

    assert deletion.status == "deleted"

    # watermark still advances past the binary file — it isn't retried forever
    head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor["last_sha"] == head
  end

  test "lockfiles, minified bundles and oversized files are staged as deletions, not content",
       ctx do
    big = String.duplicate("line of generated text\n", 12_000)

    commit(ctx.src, [
      {"yarn.lock", "lodash@^4: version 4.17.21\n"},
      {"app.min.js", "var a=1;\n"},
      {"dump.txt", big},
      {"app.py", "def a(): pass\n"}
    ])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")
    assert Enum.map(raws, & &1.natural_key) == ["repo:#{ctx.source.id}:app.py"]

    deleted =
      Repo.all(from p in PendingChunk, where: p.status == "deleted", select: p.metadata["path"])

    assert Enum.sort(deleted) == ["app.min.js", "dump.txt", "yarn.lock"]
  end

  test "indexable?/2 keeps regular source files" do
    assert RepoSync.indexable?("lib/app.ex", "defmodule App do\nend\n")
    assert RepoSync.indexable?("docs/lock.md", "# Locking\n")
    refute RepoSync.indexable?("frontend/package-lock.json", "{}")
    refute RepoSync.indexable?("infra/.terraform.lock.hcl", "provider {}")
  end

  test "a repo with invalid-UTF-8-but-no-NUL content stages it as a deletion entry too", ctx do
    File.write!(Path.join(ctx.src, "mystery.bin"), <<255, 254>> <> "not valid utf8")
    commit(ctx.src, [{"app.py", "def a(): pass\n"}])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")
    assert Enum.map(raws, & &1.natural_key) == ["repo:#{ctx.source.id}:app.py"]

    deletion =
      Repo.one!(
        from p in PendingChunk, where: p.natural_key == ^"repo:#{ctx.source.id}:mystery.bin"
      )

    assert deletion.status == "deleted"
  end

  test "a file that turns binary stages a deletion entry, not a dropped row — the owner then reconciles its chunks away",
       ctx do
    commit(ctx.src, [{"icon.dat", "not binary yet\n"}])
    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
    Repo.delete_all(PendingChunk)

    # Simulate icon.dat having already been indexed while it was still text.
    Repo.insert!(%Chunk{
      source_id: ctx.source.id,
      source_type: :git_repo,
      chunk_key: "bk1",
      content_hash: "h",
      content: "not binary yet",
      context_breadcrumb: "icon.dat",
      metadata: %{"path" => "icon.dat"}
    })

    File.write!(Path.join(ctx.src, "icon.dat"), <<0, 255, 216, 0>>)
    git!(ctx.src, ["add", "-A"])
    git!(ctx.src, ["commit", "-qm", "now binary"])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    # Staged as an identity-only deletion entry — NOT silently dropped by
    # insert_raw_all/1's own binary guard, and NOT staged as a content row.
    deletion =
      Repo.one!(from p in PendingChunk, where: p.natural_key == ^"repo:#{ctx.source.id}:icon.dat")

    assert deletion.status == "deleted"
    assert deletion.raw_content == nil
    assert deletion.metadata == %{"path" => "icon.dat"}

    # Driving the real staging seam through to the owner: applying this entry
    # reconciles the file's prior (text-era) chunk away.
    on_exit(fn -> SourceOwner.stop(ctx.source.id) end)
    assert {:ok, _stats} = SourceOwner.drain(ctx.source.id)
    assert Repo.aggregate(from(c in Chunk, where: c.chunk_key == "bk1"), :count, :id) == 0
  end

  test "a repo with a submodule syncs the real files and skips the gitlink entirely", ctx do
    sub = Path.join(System.tmp_dir!(), "reposync-sub-#{System.unique_integer([:positive])}")
    File.mkdir_p!(sub)
    on_exit(fn -> File.rm_rf(sub) end)
    git!(sub, ["init", "-q"])
    git!(sub, ["config", "user.email", "t@t"])
    git!(sub, ["config", "user.name", "t"])
    File.write!(Path.join(sub, "f.txt"), "hi\n")
    git!(sub, ["add", "."])
    git!(sub, ["commit", "-qm", "sub"])
    sub_sha = String.trim(git!(sub, ["rev-parse", "HEAD"]))

    commit(ctx.src, [{"app.py", "def a(): pass\n"}])
    git!(ctx.src, ["update-index", "--add", "--cacheinfo", "160000,#{sub_sha},sublib"])
    git!(ctx.src, ["commit", "-qm", "add submodule"])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")
    assert Enum.map(raws, & &1.natural_key) == ["repo:#{ctx.source.id}:app.py"]

    # no staged row for the gitlink path
    refute Repo.get_by(PendingChunk, natural_key: "repo:#{ctx.source.id}:sublib")

    # job completed (didn't retry-forever the way a job-fatal submodule would),
    # and the watermark advanced past the submodule commit
    head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor["last_sha"] == head
  end

  test "an empty repo (no commits) completes as a no-op — no rows, no watermark", ctx do
    # ctx.src was git-init'd by setup but nothing was ever committed to it.
    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    assert Repo.aggregate(from(p in PendingChunk), :count, :id) == 0

    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor == %{}
    assert is_nil(Map.get(state.cursor, "last_sha"))
  end

  test "a repo that starts empty and later gains commits syncs normally on the next tick", ctx do
    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor == %{}

    commit(ctx.src, [{"a.py", "def a(): pass\n"}])

    assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

    raws = Repo.all(from p in PendingChunk, where: p.status == "raw")
    assert Enum.map(raws, & &1.natural_key) == ["repo:#{ctx.source.id}:a.py"]

    head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
    state = Repo.get_by!(SyncState, source_id: ctx.source.id)
    assert state.cursor["last_sha"] == head
  end

  describe "full: true (graph backfill)" do
    test "stages every file with force: true even when HEAD is unchanged, cursor still advances",
         ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}, {"b.py", "def b(): pass\n"}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
      Repo.delete_all(PendingChunk)

      head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
      assert Repo.get_by!(SyncState, source_id: ctx.source.id).cursor["last_sha"] == head

      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})

      raws = Repo.all(from p in PendingChunk, where: p.status == "raw")

      assert Enum.sort(Enum.map(raws, & &1.natural_key)) ==
               ["repo:#{ctx.source.id}:a.py", "repo:#{ctx.source.id}:b.py"]

      assert Enum.all?(raws, & &1.force)
      assert Repo.get_by!(SyncState, source_id: ctx.source.id).cursor["last_sha"] == head
    end

    test "a plain sync stages with force: false", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

      assert [%PendingChunk{force: false}] = Repo.all(PendingChunk)
    end

    test "ignores a stale cursor and re-stages files unchanged since it, advancing it to HEAD",
         ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}])
      first = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))
      commit(ctx.src, [{"b.py", "def b(): pass\n"}])
      head = String.trim(git!(ctx.src, ["rev-parse", "HEAD"]))

      Repo.insert!(%SyncState{source_id: ctx.source.id, cursor: %{"last_sha" => first}})

      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})

      assert Repo.all(from p in PendingChunk, select: p.natural_key) |> Enum.sort() ==
               ["repo:#{ctx.source.id}:a.py", "repo:#{ctx.source.id}:b.py"]

      assert Repo.get_by!(SyncState, source_id: ctx.source.id).cursor["last_sha"] == head
    end

    defp sync_and_drain(ctx, args \\ %{}) do
      assert :ok = perform_job(RepoSync, Map.merge(%{"source_id" => ctx.source.id}, args))
      on_exit(fn -> SourceOwner.stop(ctx.source.id) end)
      assert {:ok, _stats} = SourceOwner.drain(ctx.source.id)
    end

    defp indexed_paths(ctx) do
      Repo.all(
        from c in Chunk,
          where: c.source_id == ^ctx.source.id,
          distinct: true,
          select: fragment("?->>'path'", c.metadata)
      )
      |> Enum.sort()
    end

    defp rm_commit(ctx, path) do
      File.rm!(Path.join(ctx.src, path))
      git!(ctx.src, ["add", "-A"])
      git!(ctx.src, ["commit", "-qm", "rm"])
    end

    test "a file deleted since the cursor is reconciled away by a full sync", ctx do
      commit(ctx.src, [{"keep.py", "def k(): pass\n"}, {"gone.py", "def g(): pass\n"}])
      sync_and_drain(ctx)
      assert indexed_paths(ctx) == ["gone.py", "keep.py"]

      rm_commit(ctx, "gone.py")
      sync_and_drain(ctx, %{"full" => true})

      assert indexed_paths(ctx) == ["keep.py"]
    end

    test "leaves alone what another worker indexes and its cursor", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}])
      sync_and_drain(ctx)

      pull_request = GitHubDocs.row(ctx.source, "pulls", 1, "# Fix", %{"name" => "PR #1"})
      {:ok, _} = PendingChunks.insert_raw_all([pull_request])
      SyncCursor.put!(ctx.source.id, %{"pull_requests" => %{"watermark" => "w"}})

      # Excluding everything in the repository doesn't reach it either.
      ctx.source |> Ecto.Changeset.change(config: %{"exclude" => ["**"]}) |> Repo.update!()
      sync_and_drain(ctx, %{"full" => true})

      assert indexed_paths(ctx) == [".git/pulls/1"]
      assert SyncCursor.get(ctx.source.id, "pull_requests") == %{"watermark" => "w"}
      assert SyncCursor.get(ctx.source.id, "exclude") == ["**"]
    end

    test "a path under .git in the repository can't pass for a GitHub document", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}])
      # Git refuses to add one, but not to clone one.
      tree = git!(ctx.src, ["rev-parse", "HEAD^{tree}"]) |> String.trim()
      pipe = ~s(printf '040000 tree #{tree}\\t.git\\n' | git mktree)
      {forged, 0} = System.cmd("sh", ["-c", pipe], cd: ctx.src)
      head = git!(ctx.src, ["commit-tree", String.trim(forged), "-m", "x"]) |> String.trim()
      git!(ctx.src, ["update-ref", "HEAD", head])

      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})
      assert Repo.all(PendingChunk) == []
    end

    test "a rename removes the old path and indexes the new one on a full sync", ctx do
      commit(ctx.src, [{"old.py", "def moved(): pass\n"}])
      sync_and_drain(ctx)

      git!(ctx.src, ["mv", "old.py", "new.py"])
      git!(ctx.src, ["commit", "-qm", "mv"])
      sync_and_drain(ctx, %{"full" => true})

      assert indexed_paths(ctx) == ["new.py"]
    end

    test "a deletion whose raw row was staged but never applied is superseded", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}, {"gone.py", "def g(): pass\n"}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
      rm_commit(ctx, "gone.py")

      sync_and_drain(ctx, %{"full" => true})

      assert indexed_paths(ctx) == ["a.py"]
    end

    test "a full sync with nothing deleted stages no deletion entries", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}, {"b.py", "def b(): pass\n"}])
      sync_and_drain(ctx)

      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})

      assert Repo.all(from p in PendingChunk, where: p.status == "deleted") == []
    end

    test "still applies the generated-file skip rule", ctx do
      commit(ctx.src, [{"a.py", "def a(): pass\n"}, {"mix.lock", "%{}\n"}])

      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})

      statuses = Map.new(Repo.all(PendingChunk), &{&1.natural_key, &1.status})

      assert statuses == %{
               "repo:#{ctx.source.id}:a.py" => "raw",
               "repo:#{ctx.source.id}:mix.lock" => "deleted"
             }
    end

    for {label, attrs} <- [inactive: %{active: false}, denied: %{policy: :deny}] do
      test "a #{label} source is cancelled — nothing staged, cursor untouched", ctx do
        commit(ctx.src, [{"a.py", "def a(): pass\n"}])

        ctx.source
        |> Ecto.Changeset.change(Map.to_list(unquote(Macro.escape(attrs))))
        |> Repo.update!()

        assert {:cancel, :ineligible} =
                 perform_job(RepoSync, %{"source_id" => ctx.source.id, "full" => true})

        assert Repo.aggregate(PendingChunk, :count, :id) == 0
        assert Repo.get_by(SyncState, source_id: ctx.source.id) == nil
      end
    end
  end

  describe "elixir files" do
    test "are staged with lang elixir", ctx do
      commit(ctx.src, [{"a.ex", "defmodule A do\nend\n"}, {"t.exs", "IO.puts(1)\n"}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})

      langs = Map.new(Repo.all(PendingChunk), &{&1.natural_key, &1.lang})

      assert langs == %{
               "repo:#{ctx.source.id}:a.ex" => "elixir",
               "repo:#{ctx.source.id}:t.exs" => "elixir"
             }
    end

    @tag :tree_sitter
    test "ingest with tree-sitter yields ok chunks and graph entities", ctx do
      prev = Application.get_env(:retrieval_node, :chunking_impl)
      Application.put_env(:retrieval_node, :chunking_impl, RetrievalNode.Chunking.TreeSitterImpl)
      on_exit(fn -> Application.put_env(:retrieval_node, :chunking_impl, prev) end)

      commit(ctx.src, [{"pay.ex", "defmodule Pay do\n  def run(x), do: x\nend\n"}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
      on_exit(fn -> SourceOwner.stop(ctx.source.id) end)
      assert {:ok, _stats} = SourceOwner.drain(ctx.source.id)

      chunks = Repo.all(from c in Chunk, where: c.source_id == ^ctx.source.id)
      assert chunks != []

      names =
        Repo.all(
          from e in RetrievalNode.Graph.Entity,
            where: e.source_id == ^ctx.source.id,
            select: e.qualified_name
        )

      assert "Pay.run" in names
    end

    @tag :tree_sitter
    test "text outside defs stays indexed while the graph still has the def", ctx do
      prev = Application.get_env(:retrieval_node, :chunking_impl)
      Application.put_env(:retrieval_node, :chunking_impl, RetrievalNode.Chunking.TreeSitterImpl)
      on_exit(fn -> Application.put_env(:retrieval_node, :chunking_impl, prev) end)

      src = """
      defmodule PayTest do
        @moduledoc "Covers the payment flow."
        use ExUnit.Case

        def helper(x), do: x

        test "pays the order" do
          assert helper(1) == 1
        end
      end
      """

      commit(ctx.src, [{"pay_test.exs", src}])
      assert :ok = perform_job(RepoSync, %{"source_id" => ctx.source.id})
      on_exit(fn -> SourceOwner.stop(ctx.source.id) end)
      assert {:ok, _stats} = SourceOwner.drain(ctx.source.id)

      text =
        Repo.all(from c in Chunk, where: c.source_id == ^ctx.source.id, select: c.content)
        |> Enum.join("\n")

      assert text =~ "Covers the payment flow."
      assert text =~ ~s(test "pays the order")
      assert text =~ "use ExUnit.Case"

      statuses =
        Repo.all(
          from c in Chunk,
            where: c.source_id == ^ctx.source.id,
            distinct: true,
            select: c.parse_status
        )

      assert statuses == [:ok]

      names =
        Repo.all(
          from e in RetrievalNode.Graph.Entity,
            where: e.source_id == ^ctx.source.id,
            select: e.qualified_name
        )

      assert "PayTest.helper" in names
    end
  end
end
