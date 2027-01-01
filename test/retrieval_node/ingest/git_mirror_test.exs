defmodule RetrievalNode.Ingest.GitMirrorTest do
  # async: false — mutates the global :git_mirror_root config. Exercises real git
  # against a throwaway local repo (git is always present in dev/CI).
  use ExUnit.Case, async: false

  alias RetrievalNode.Ingest.GitMirror

  setup do
    root = Path.join(System.tmp_dir!(), "gm-test-#{System.unique_integer([:positive])}")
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

    File.write!(Path.join(src, "app.py"), "def hello():\n    return 1\n")
    git!(src, ["add", "."])
    git!(src, ["commit", "-qm", "first"])
    sha1 = String.trim(git!(src, ["rev-parse", "HEAD"]))

    File.write!(
      Path.join(src, "app.py"),
      "def hello():\n    return 1\n\ndef bye():\n    return 2\n"
    )

    File.write!(Path.join(src, "LICENSE"), "MIT\n")
    git!(src, ["add", "."])
    git!(src, ["commit", "-qm", "second"])
    sha2 = String.trim(git!(src, ["rev-parse", "HEAD"]))

    {:ok, _} = GitMirror.ensure_mirror("acme/app", "file://" <> src)
    %{sha1: sha1, sha2: sha2, url: "file://" <> src}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  # A repo with `file_count` files of `lines_per_file` matching lines each (well
  # under git grep's own `-m 100` per-file cap when lines_per_file <= 100), padded
  # so the raw `git grep -z -n` output is comfortably larger than a single pipe
  # read — large enough that a tiny grep_max_bytes/grep_max_matches budget is
  # guaranteed to cut mid-stream rather than land on a chunk boundary that already
  # holds everything.
  defp seed_repo_with_many_matches(slug, file_count, lines_per_file) do
    # unique_integer/1 repeats across BEAM runs and this dir used to leak, so a
    # later `mix test` could land on a previous run's repo, write byte-identical
    # files, and fail the commit with "nothing to commit". OS-pid-qualify the
    # path, clear any leftover, and clean up after the test.
    src =
      Path.join(
        System.tmp_dir!(),
        "gm-biggrep-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(src)
    File.mkdir_p!(src)
    on_exit(fn -> File.rm_rf(src) end)
    git!(src, ["init", "-q"])
    git!(src, ["config", "user.email", "t@t"])
    git!(src, ["config", "user.name", "t"])

    line = "needle " <> String.duplicate("x", 100)
    content = String.duplicate(line <> "\n", lines_per_file)

    for i <- 1..file_count do
      File.write!(Path.join(src, "f#{i}.txt"), content)
    end

    git!(src, ["add", "."])
    git!(src, ["commit", "-qm", "many matches"])

    {:ok, _} = GitMirror.ensure_mirror(slug, "file://" <> src)
    :ok
  end

  # W1 fix: grep_receive/5 SIGKILLs the abandoned `git grep` OS process itself
  # (Port.close/1 alone only detaches Erlang — git keeps walking the tree until
  # its next stdout write hits SIGPIPE, which can lag arbitrarily). Confirm no
  # `git grep` process against this mirror survives, polling briefly since the
  # kill is delivered asynchronously (not instant).
  defp assert_git_grep_process_gone(gitdir) do
    deadline = System.monotonic_time(:millisecond) + 1_000
    wait_until_git_grep_process_gone(gitdir, deadline)
  end

  defp wait_until_git_grep_process_gone(gitdir, deadline) do
    if git_grep_process_running?(gitdir) do
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(25)
        wait_until_git_grep_process_gone(gitdir, deadline)
      else
        flunk("a git grep process against #{gitdir} is still running 1s after truncation")
      end
    else
      :ok
    end
  end

  defp git_grep_process_running?(gitdir) do
    case System.cmd("pgrep", ["-f", gitdir], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split("\n", trim: true) != []
      _ -> false
    end
  end

  defp assert_well_formed(matches) do
    for m <- matches do
      assert m.repo == "acme/biggrep"
      assert is_binary(m.path) and m.path != ""
      assert is_integer(m.line) and m.line > 0
      assert is_binary(m.text) and m.text =~ "needle"
    end
  end

  test "head_sha resolves HEAD to the latest commit", %{sha2: sha2} do
    assert {:ok, ^sha2} = GitMirror.head_sha("acme/app")
  end

  test "changed_files with nil old_sha lists every file at the ref", %{sha2: sha2} do
    assert {:ok, files} = GitMirror.changed_files("acme/app", nil, sha2)
    assert Enum.sort(files) == ["LICENSE", "app.py"]
  end

  test "changed_files diffs two shas", %{sha1: sha1, sha2: sha2} do
    assert {:ok, files} = GitMirror.changed_files("acme/app", sha1, sha2)
    # app.py changed and LICENSE was added between the two commits.
    assert Enum.sort(files) == ["LICENSE", "app.py"]
  end

  test "a warning that git prints first hides no file", %{sha1: sha1, sha2: sha2} do
    {:ok, mirror} = GitMirror.mirror_path("acme/app")
    File.write!(Path.join(mirror, "objects/info/alternates"), "/nonexistent/objects\n")
    assert git!(mirror, ["ls-tree", "-r", sha2]) =~ ~r/\Aerror: /

    assert {:ok, ["LICENSE", "app.py"]} = GitMirror.changed_files("acme/app", nil, sha2)

    assert {:ok, [modified: "LICENSE", modified: "app.py"]} =
             GitMirror.changed_entries("acme/app", sha1, sha2)
  end

  test "show returns a file's exact bytes at HEAD" do
    assert {:ok, "MIT\n"} = GitMirror.show("acme/app", "LICENSE")
  end

  test "show of a missing file returns a git error tuple, without what git printed" do
    assert {:error, {:git, _code, message}} = GitMirror.show("acme/app", "nope.txt")
    assert message =~ ~r/^git [a-z-]+ failed \(output withheld\)$/
  end

  test "grep returns {repo, path, line, text} matches, not truncated" do
    assert {:ok, [match], false} = GitMirror.grep("acme/app", "def bye")
    assert match.repo == "acme/app"
    assert match.path == "app.py"
    assert match.text == "def bye():"
    assert is_integer(match.line)
  end

  test "grep with no matches is an empty list, not an error, not truncated" do
    assert {:ok, [], false} = GitMirror.grep("acme/app", "zzz_no_such_token")
  end

  test "grep with an invalid pattern surfaces a git error" do
    assert {:error, {:git, code, _out}} = GitMirror.grep("acme/app", "[")
    assert code not in [0, 1]
  end

  test "grep distinguishes an unresolvable ref from an invalid pattern" do
    {:ok, gitdir} = GitMirror.mirror_path("acme/app")

    assert {:error, {:git, _, _}} = GitMirror.grep("acme/app", "[")
    assert {:error, :unresolved_ref} = GitMirror.grep("acme/app", "hello", "no-such-ref")

    # git grep takes a tree as well as a commit; a bad pattern there is still a
    # pattern error.
    tree = gitdir |> git!(["rev-parse", "HEAD^{tree}"]) |> String.trim()
    assert {:ok, [_ | _], _} = GitMirror.grep("acme/app", "hello", tree)
    assert {:error, {:git, _, _}} = GitMirror.grep("acme/app", "[", tree)

    git!(gitdir, ["symbolic-ref", "HEAD", "refs/heads/does-not-exist"])
    assert {:error, :unresolved_ref} = GitMirror.grep("acme/app", "hello")
    # A bad pattern against a broken HEAD is indistinguishable by design: the ref
    # is probed first on any failure.
    assert {:error, :unresolved_ref} = GitMirror.grep("acme/app", "[")
  end

  test "ensure_mirror on an existing mirror takes the fetch path (not clone)" do
    # setup already cloned acme/app; a second call must succeed via git fetch.
    assert {:ok, _path} = GitMirror.ensure_mirror("acme/app", "file://irrelevant")
  end

  describe "mirror HEAD follows the upstream default branch" do
    defp src_of(url), do: String.replace_prefix(url, "file://", "")

    defp mirror_head(slug) do
      {:ok, path} = GitMirror.mirror_path(slug)
      String.trim(git!(path, ["symbolic-ref", "HEAD"]))
    end

    test "an upstream default-branch rename is followed (HEAD would dangle after prune)", %{
      url: url,
      sha2: sha2
    } do
      src = src_of(url)
      git!(src, ["branch", "-m", "trunk-a"])
      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)
      git!(src, ["branch", "-m", "trunk-b"])
      File.write!(Path.join(src, "new.txt"), "x\n")
      git!(src, ["add", "."])
      git!(src, ["commit", "-qm", "third"])
      sha3 = String.trim(git!(src, ["rev-parse", "HEAD"]))

      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)

      assert mirror_head("acme/app") == "refs/heads/trunk-b"
      assert {:ok, ^sha3} = GitMirror.head_sha("acme/app")
      refute sha3 == sha2
    end

    test "switching the default to another existing branch is followed", %{url: url} do
      src = src_of(url)
      old = String.trim(git!(src, ["symbolic-ref", "--short", "HEAD"]))
      git!(src, ["checkout", "-qb", "other"])
      File.write!(Path.join(src, "other.txt"), "o\n")
      git!(src, ["add", "."])
      git!(src, ["commit", "-qm", "other tip"])
      other_tip = String.trim(git!(src, ["rev-parse", "HEAD"]))

      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)

      assert mirror_head("acme/app") == "refs/heads/other"
      assert {:ok, ^other_tip} = GitMirror.head_sha("acme/app")
      assert {:ok, _} = GitMirror.head_sha("acme/app", "refs/heads/" <> old)
    end

    test "a default branch outside safe_ref/1's alphabet is still followed", %{url: url} do
      # Legal git branch names that the MCP-facing ref allowlist rejects (leading
      # underscore, `+`): the remote's default must be followed whatever git
      # itself accepts, or the prune leaves HEAD dangling.
      src = src_of(url)

      for branch <- ["_main", "rel+1"] do
        git!(src, ["branch", "-m", branch])
        assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)
        assert mirror_head("acme/app") == "refs/heads/" <> branch
        assert {:ok, _sha} = GitMirror.head_sha("acme/app")
      end
    end

    test "a detached mirror HEAD is repointed at the default branch", %{url: url, sha2: sha2} do
      {:ok, path} = GitMirror.mirror_path("acme/app")
      default = mirror_head("acme/app")
      git!(path, ["update-ref", "--no-deref", "HEAD", sha2])

      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)
      assert mirror_head("acme/app") == default
    end

    test "an unchanged default branch leaves HEAD untouched", %{url: url, sha2: sha2} do
      before = mirror_head("acme/app")
      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)
      assert mirror_head("acme/app") == before
      assert {:ok, ^sha2} = GitMirror.head_sha("acme/app")
    end

    test "an existing mirror of an empty upstream still reports :empty_repo" do
      empty_src =
        Path.join(System.tmp_dir!(), "gm-empty-src2-#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_src)
      on_exit(fn -> File.rm_rf(empty_src) end)
      git!(empty_src, ["init", "-q"])
      url = "file://" <> empty_src

      {:ok, _} = GitMirror.ensure_mirror("acme/empty2", url)
      assert {:ok, _} = GitMirror.ensure_mirror("acme/empty2", url)
      assert {:error, :empty_repo} = GitMirror.head_sha("acme/empty2")
    end
  end

  describe "submodules (gitlinks)" do
    # Adds a gitlink entry at `sublib` via update-index --cacheinfo (mode 160000)
    # rather than `git submodule add`, which would need a real submodule repo
    # reachable over a configured protocol — the low-level cacheinfo form gets the
    # same tree entry without any of that network/config machinery. Committed in
    # the working-tree `src` repo (not the bare mirror directly), then fetched
    # into the mirror the same way any real update would arrive.
    setup %{sha1: sha1, url: url} do
      src = String.trim_leading(url, "file://")

      sub = Path.join(System.tmp_dir!(), "gm-sub-#{System.unique_integer([:positive])}")
      File.mkdir_p!(sub)
      on_exit(fn -> File.rm_rf(sub) end)
      git!(sub, ["init", "-q"])
      git!(sub, ["config", "user.email", "t@t"])
      git!(sub, ["config", "user.name", "t"])
      File.write!(Path.join(sub, "f.txt"), "hi\n")
      git!(sub, ["add", "."])
      git!(sub, ["commit", "-qm", "sub"])
      sub_sha = String.trim(git!(sub, ["rev-parse", "HEAD"]))

      git!(src, ["update-index", "--add", "--cacheinfo", "160000,#{sub_sha},sublib"])
      git!(src, ["commit", "-qm", "add submodule"])
      sha3 = String.trim(git!(src, ["rev-parse", "HEAD"]))

      {:ok, _path} = GitMirror.ensure_mirror("acme/app", url)

      %{sha3: sha3, sub_sha: sub_sha, sha1: sha1}
    end

    test "changed_files (first sync / ls-tree) excludes the gitlink path", %{sha3: sha3} do
      assert {:ok, files} = GitMirror.changed_files("acme/app", nil, sha3)
      assert "sublib" not in files
      assert Enum.sort(files) == ["LICENSE", "app.py"]
    end

    test "changed_files (diff) excludes the gitlink path", %{sha1: sha1, sha3: sha3} do
      assert {:ok, files} = GitMirror.changed_files("acme/app", sha1, sha3)
      assert "sublib" not in files
      assert "LICENSE" in files
    end

    test "changed_entries excludes the gitlink path but keeps real files", %{
      sha1: sha1,
      sha3: sha3
    } do
      assert {:ok, entries} = GitMirror.changed_entries("acme/app", sha1, sha3)
      paths = Enum.map(entries, &elem(&1, 1))
      assert "sublib" not in paths
      # Non-rename/copy/delete statuses (including a plain "A") collapse to
      # :modified here — unchanged from the pre-existing --name-status behavior;
      # RepoSync treats :modified and :added identically (both "present").
      assert {:modified, "LICENSE"} in entries
    end
  end

  describe "empty repos" do
    test "head_sha on a brand-new repo with no commits returns :empty_repo" do
      empty_src =
        Path.join(System.tmp_dir!(), "gm-empty-src-#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_src)
      on_exit(fn -> File.rm_rf(empty_src) end)
      git!(empty_src, ["init", "-q"])

      {:ok, _} = GitMirror.ensure_mirror("acme/empty", "file://" <> empty_src)

      assert {:error, :empty_repo} = GitMirror.head_sha("acme/empty")
    end

    test "head_sha on a non-empty repo with a bad custom ref is a plain git error, not :empty_repo" do
      assert {:error, {:git, _code, _msg}} = GitMirror.head_sha("acme/app", "nope-no-such-ref")
    end
  end

  describe "grep output budgets" do
    setup do
      on_exit(fn ->
        Application.delete_env(:retrieval_node, :grep_max_bytes)
        Application.delete_env(:retrieval_node, :grep_max_matches)
      end)

      seed_repo_with_many_matches("acme/biggrep", 30, 100)
      :ok
    end

    test "a tiny byte budget truncates output without partial-record garbage" do
      Application.put_env(:retrieval_node, :grep_max_bytes, 5_000)
      Application.put_env(:retrieval_node, :grep_max_matches, 1_000_000)

      assert {:ok, matches, true} = GitMirror.grep("acme/biggrep", "needle")
      assert matches != []
      # 30 files × 100 lines = 3000 possible matches; the budget must have cut early.
      assert length(matches) < 3_000
      assert_well_formed(matches)
    end

    test "a tiny byte budget kills the abandoned git grep OS process, not just the port" do
      Application.put_env(:retrieval_node, :grep_max_bytes, 5_000)
      Application.put_env(:retrieval_node, :grep_max_matches, 1_000_000)

      {:ok, gitdir} = GitMirror.mirror_path("acme/biggrep")

      assert {:ok, matches, true} = GitMirror.grep("acme/biggrep", "needle")
      assert matches != []

      assert_git_grep_process_gone(gitdir)
    end

    test "a tiny match budget truncates output without partial-record garbage" do
      Application.put_env(:retrieval_node, :grep_max_matches, 10)
      Application.put_env(:retrieval_node, :grep_max_bytes, 10_000_000)

      assert {:ok, matches, true} = GitMirror.grep("acme/biggrep", "needle")
      assert matches != []
      assert length(matches) < 3_000
      assert_well_formed(matches)
    end

    test "a generous budget returns every match, not truncated" do
      Application.put_env(:retrieval_node, :grep_max_bytes, 10_000_000)
      Application.put_env(:retrieval_node, :grep_max_matches, 1_000_000)

      assert {:ok, matches, false} = GitMirror.grep("acme/biggrep", "needle")
      assert length(matches) == 3_000
      assert_well_formed(matches)
    end
  end

  describe "safety guards" do
    test "show rejects a path-traversal path" do
      assert {:error, :invalid_path} = GitMirror.show("acme/app", "../../../etc/passwd")
    end

    test "mirror_path rejects a traversal repo slug" do
      assert {:error, :invalid_repo} = GitMirror.mirror_path("../evil")
    end

    test "a git-option-injection ref is rejected everywhere (no RCE / file write)" do
      # `--output=…` / `--open-files-in-pager=…` would be a git flag; safe_ref blocks it.
      assert {:error, :invalid_ref} = GitMirror.show("acme/app", "app.py", "--output=/tmp/pwn")

      assert {:error, :invalid_ref} =
               GitMirror.grep("acme/app", "x", "--open-files-in-pager=touch /tmp/pwn")

      assert {:error, :invalid_ref} = GitMirror.head_sha("acme/app", "-abc")
      assert {:error, :invalid_ref} = GitMirror.changed_files("acme/app", nil, "--flag")
      refute File.exists?("/tmp/pwn")
    end

    test "ensure_mirror rejects a non-allowlisted transport (ext:: RCE vector)" do
      assert {:error, :invalid_url} = GitMirror.ensure_mirror("evil", "ext::sh -c whoami")
      assert {:error, :invalid_url} = GitMirror.ensure_mirror("evil", "-oProxyCommand=x")

      # Accepted in a source once.
      for url <- [
            "https://me:s3cret",
            "https://me n:s3cret/a",
            "https://me:a\nb@h/a",
            "https:///a",
            "ssh://me:s3cret@h/a",
            "git://me:s3cret@h/a"
          ],
          do: assert({:error, :invalid_url} = GitMirror.ensure_mirror("evil", url))

      # Nothing listens there.
      assert {:error, {:git, 128, _}} = GitMirror.ensure_mirror("v6", "git://[::1]:1/a")
    end
  end

  describe "git tasks are not linked to the caller" do
    test "a caller trapping exits gets no stray :EXIT from a finished git task" do
      Process.flag(:trap_exit, true)

      assert {:ok, _} = GitMirror.show("acme/app", "app.py")
      assert {:ok, _, _} = GitMirror.grep("acme/app", "hello")

      refute_receive {:EXIT, _pid, _reason}, 200
    end

    test "returns an error tuple, not a crash, while the task supervisor is down" do
      sup = RetrievalNode.GitTaskSupervisor
      :ok = Supervisor.terminate_child(RetrievalNode.Supervisor, sup)
      on_exit(fn -> {:ok, _} = Supervisor.restart_child(RetrievalNode.Supervisor, sup) end)

      assert {:error, :git_supervisor_down} = GitMirror.show("acme/app", "app.py")
      assert {:error, :git_supervisor_down} = GitMirror.grep("acme/app", "hello")
    end

    @tag :tmp_dir
    test "a caller killed mid-call does not leak the git process", %{tmp_dir: tmp} do
      # A fake `git` that records its OS pid and then hangs, found first on PATH.
      pidfile = Path.join(tmp, "git.pid")
      fake = Path.join(tmp, "git")
      File.write!(fake, "#!/bin/sh\necho $$ > '#{pidfile}'\nexec sleep 30\n")
      File.chmod!(fake, 0o755)

      path = System.get_env("PATH")
      System.put_env("PATH", tmp <> ":" <> path)
      on_exit(fn -> System.put_env("PATH", path) end)

      # Far longer than the test: only caller-death handling can stop git here.
      Application.put_env(:retrieval_node, :git_timeout_ms, 60_000)
      on_exit(fn -> Application.delete_env(:retrieval_node, :git_timeout_ms) end)

      for call <- [
            fn -> GitMirror.show("acme/app", "app.py") end,
            fn -> GitMirror.grep("acme/app", "hello") end
          ] do
        File.rm(pidfile)
        caller = spawn(call)
        os_pid = eventually(fn -> read_pid(pidfile) end)
        assert os_alive?(os_pid)

        Process.exit(caller, :kill)

        assert eventually(fn -> not os_alive?(os_pid) end),
               "git OS process #{os_pid} outlived its killed caller"
      end
    end
  end

  defp read_pid(pidfile) do
    with {:ok, contents} <- File.read(pidfile),
         {pid, "\n"} <- Integer.parse(contents) do
      pid
    else
      _ -> nil
    end
  end

  defp os_alive?(os_pid) do
    {_, code} = System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)
    code == 0
  end

  # Polls `fun` for up to ~3s, returning its first truthy result (or false).
  defp eventually(fun, attempts \\ 60) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ when attempts > 0 ->
        Process.sleep(50)
        eventually(fun, attempts - 1)

      _ ->
        false
    end
  end

  describe "timeouts are per-command" do
    test "the short default bounds show/grep but network ops use the longer one", %{url: url} do
      # 0ms = poll once; a freshly-spawned git can't have finished, so any call on
      # the default deterministically times out.
      Application.put_env(:retrieval_node, :git_timeout_ms, 0)
      on_exit(fn -> Application.delete_env(:retrieval_node, :git_timeout_ms) end)

      # show/grep use the (now 1ms) default → they time out.
      assert {:error, :git_timeout} = GitMirror.show("acme/app", "app.py")
      assert {:error, :git_timeout} = GitMirror.grep("acme/app", "hello")

      # ensure_mirror on the existing mirror (the fetch and every HEAD-following
      # step after it) uses network_timeout, which the 0ms default doesn't touch →
      # it still succeeds, and not because a timed-out step was swallowed.
      assert {:ok, _path} = GitMirror.ensure_mirror("acme/app", url)
    end
  end
end
