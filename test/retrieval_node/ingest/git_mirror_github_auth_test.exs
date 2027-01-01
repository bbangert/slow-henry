defmodule RetrievalNode.Ingest.GitMirrorGitHubAuthTest do
  # async: false — swaps PATH and the global :github / :git_mirror_root config.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Ingest.GitMirror
  alias RetrievalNode.Ingest.Workers.RepoSync
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.Secrets

  @moduletag :tmp_dir

  @token "s3cr3t-tok"
  @github "https://github.com/acme/app.git"

  # A fake `git`. It logs its arguments, then has the real git resolve the
  # credential the same `-c` options give for github.com and for another host,
  # and fails with what `reply` holds (or succeeds, without one).
  setup %{tmp_dir: dir} do
    real = System.find_executable("git")
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "git"), """
    #!/bin/sh
    echo "$*" >> "#{dir}/args"
    echo "prompt=$GIT_TERMINAL_PROMPT askpass=$GIT_ASKPASS ssh=$SSH_ASKPASS_REQUIRE,$SSH_ASKPASS locale=$LC_ALL" >> "#{dir}/env"
    if test "$1" = "-c"; then
      for host in github.com evil.example; do
        printf 'protocol=https\\nhost=%s\\n\\n' "$host" |
          GIT_CONFIG_GLOBAL="#{dir}/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_ASKPASS=true \\
          "#{real}" "$1" "$2" "$3" "$4" credential fill >> "#{dir}/filled-$host" 2>&1
      done
      shift 4
    fi
    test "$1" = "--git-dir" && command="$3" || command="$1"
    echo "$command token=${RN_GITHUB_TOKEN:-none}" >> "#{dir}/calls"
    if test -f "#{dir}/reply"; then cat "#{dir}/reply" >&2; exit 128; fi
    case "$command" in
      ls-remote) printf 'ref: refs/heads/main\\tHEAD\\n' ;;
      symbolic-ref) echo refs/heads/main ;;
    esac
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)

    # A helper the operator set up before GITHUB_TOKEN.
    File.write!(Path.join(dir, "gitconfig"), """
    [credential]
    \thelper = "!f() { echo username=old; echo password=old; }; f"
    """)

    path = System.get_env("PATH")

    previous =
      for key <- [:github, :git_mirror_root], do: {key, Application.get_env(:retrieval_node, key)}

    System.put_env("PATH", bin <> ":" <> path)
    Application.put_env(:retrieval_node, :github, token: @token <> "\n")
    Application.put_env(:retrieval_node, :git_mirror_root, Path.join(dir, "mirrors"))

    on_exit(fn ->
      System.put_env("PATH", path)

      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:retrieval_node, key)
        {key, value} -> Application.put_env(:retrieval_node, key, value)
      end)
    end)
  end

  defp read(dir, file), do: File.read!(Path.join(dir, file))
  defp reply(dir, text), do: File.write!(Path.join(dir, "reply"), text)

  test "the token answers for github.com only, and never appears in the arguments", %{
    tmp_dir: dir
  } do
    assert {:ok, _} = GitMirror.ensure_mirror("acme/app", @github)

    assert read(dir, "filled-github.com") =~ "username=x-access-token\npassword=#{@token}\n"
    refute read(dir, "filled-evil.example") =~ @token
    refute read(dir, "args") =~ @token
  end

  test "every command that contacts the remote has the token, and no other", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "mirrors/acme/app.git"))
    assert {:ok, _} = GitMirror.ensure_mirror("acme/app", @github)

    calls = dir |> read("calls") |> String.split("\n", trim: true)
    assert "fetch token=#{@token}" in calls
    assert "ls-remote token=#{@token}" in calls
    assert "symbolic-ref token=none" in calls
    assert "check-ref-format token=none" in calls
  end

  test "other hosts and transports don't get it", %{tmp_dir: dir} do
    for url <- [
          "https://gitlab.com/acme/app.git",
          "http://github.com/acme/app.git",
          "https://github.com.evil.example/acme/app.git",
          "https://github.com@evil.example/acme/app.git",
          "ssh://git@github.com/acme/app.git",
          "git@github.com:acme/app.git"
        ] do
      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", url)
    end

    refute read(dir, "calls") =~ @token
    refute read(dir, "args") =~ "credential"
  end

  test "a remote command never prompts, and answers in English, token or not", %{tmp_dir: dir} do
    Application.delete_env(:retrieval_node, :github)
    assert {:ok, _} = GitMirror.ensure_mirror("acme/app", "git@github.com:acme/app.git")
    assert read(dir, "env") == "prompt=0 askpass= ssh=force,false locale=C\n"
  end

  test "a refused token is explained, without showing it", %{tmp_dir: dir} do
    for refusal <- [
          "remote: Write access to repository not granted.\nfatal: unable to access '#{@github}/': The requested URL returned error: 403",
          "remote: Repository not found.\nfatal: repository '#{@github}/' not found",
          "remote: Invalid username or token.\nfatal: Authentication failed for '#{@github}/'"
        ] do
      reply(dir, refusal)

      assert {:error, {:github_access, message}} = GitMirror.ensure_mirror("acme/app", @github)
      assert message =~ "GitHub refused GITHUB_TOKEN for github.com/acme/app.git"
      assert message =~ refusal
      refute message =~ @token
    end
  end

  test "the token of a connected GitHub App is used first, and named when refused", %{
    tmp_dir: dir
  } do
    Application.put_env(:retrieval_node, :github, token: @token, client_id: "cid")
    :ok = Secrets.put(%{"github_access_token" => "app-t0ken"})
    on_exit(fn -> File.rm_rf!(Secrets.path()) end)

    assert {:ok, _} = GitMirror.ensure_mirror("acme/app", @github)
    assert read(dir, "calls") =~ "clone token=app-t0ken"
    refute read(dir, "args") =~ "app-t0ken"

    reply(dir, "remote: Repository not found.")
    assert {:error, {:github_access, message}} = GitMirror.ensure_mirror("acme/app", @github)
    assert message =~ "refused the GitHub App for github.com/acme/app.git"
    refute message =~ "app-t0ken"
  end

  test "without a valid token of the App, public repositories still sync", %{tmp_dir: dir} do
    Application.put_env(:retrieval_node, :github, client_id: "cid")

    :ok =
      Secrets.put(%{
        "github_access_token" => "app-t0ken",
        "github_access_token_expires_at" => "1",
        "github_refresh_token" => "app-ref"
      })

    on_exit(fn -> File.rm_rf!(Secrets.path()) end)

    RetrievalNode.SecretsCase.github_unreachable()

    capture_log(fn ->
      assert {:ok, _} = GitMirror.ensure_mirror("acme/app", @github)
      refute read(dir, "calls") =~ "app-t0ken"

      reply(dir, "fatal: could not read Username for 'https://github.com'")
      assert {:error, {:github_access, message}} = GitMirror.ensure_mirror("acme/app", @github)
      assert message =~ "github.com/acme/app.git can't be read: the GitHub App has no valid token"
    end)
  end

  test "a private repository without a token asks for one", %{tmp_dir: dir} do
    Application.put_env(:retrieval_node, :github, token: " ")

    reply(
      dir,
      "fatal: could not read Username for 'https://github.com': terminal prompts disabled"
    )

    assert {:error, {:github_access, message}} = GitMirror.ensure_mirror("acme/app", @github)
    assert message =~ "set GITHUB_TOKEN"
  end

  test "a refused password in the URL is not blamed on the token, nor shown", %{tmp_dir: dir} do
    reply(dir, "fatal: Authentication failed for '#{@github}/'")

    assert {:error, {:github_access, message}} =
             GitMirror.ensure_mirror("acme/app", "https://me:old-pat@github.com/acme/app.git")

    assert message =~ "refused the password in the source's URL for github.com/acme/app.git"
    refute message =~ "old-pat"
  end

  test "any other failure, or any other host's, keeps git's own error", %{tmp_dir: dir} do
    reply(dir, "fatal: unable to access: The requested URL returned error: 502")
    assert {:error, {:git, 128, _}} = GitMirror.ensure_mirror("acme/app", @github)

    reply(dir, "fatal: Authentication failed for 'https://gitlab.com/acme/app.git/'")

    assert {:error, {:git, 128, _}} =
             GitMirror.ensure_mirror("acme/app", "https://gitlab.com/acme/app.git")
  end

  # Git itself leaves these two in.
  test "no password of a URL is left in git's error", %{tmp_dir: dir} do
    # After a url without a path, the rest of the message goes too.
    for {url, message, left} <- [
          {"https://me:pa%2Fs3cret@h/x.git",
           "fatal: unable to access 'https://me:pa/s3cret@h/x.git/'", "see https://git-scm.com"},
          {"https://s3cret@github.com/a/b",
           "could not read Password for 'https://s3cret@github.com'", "could not read Password"}
        ] do
      reply(dir, message <> ": no\nhint: see https://git-scm.com")
      assert {:error, error} = GitMirror.ensure_mirror("acme/app", url)
      refute inspect(error) =~ "cret"
      assert inspect(error) =~ left
    end
  end

  test "a git that can't be started doesn't log the token" do
    # Port.open/2 refuses a NUL in an environment variable.
    Application.put_env(:retrieval_node, :github, token: @token <> "\0")

    log =
      capture_log(fn ->
        assert {:error, _} = GitMirror.ensure_mirror("acme/app", @github)
      end)

    assert log =~ "git_not_started"
    # The charlist would print as integers, so look for the variable.
    refute log =~ "RN_GITHUB_TOKEN"
  end

  test "a sync of a repository the token can't read fails with a warning", %{tmp_dir: dir} do
    reply(dir, "fatal: unable to access '#{@github}/': The requested URL returned error: 403")

    source =
      Repo.insert!(%Source{source_type: :git_repo, name: "acme/app", identifier: @github})

    log =
      capture_log(fn ->
        assert {:error, {:github_access, _}} = perform_job(RepoSync, %{"source_id" => source.id})
      end)

    assert log =~ "source=acme/app not synced: GitHub refused GITHUB_TOKEN"
    refute log =~ @token
  end
end
