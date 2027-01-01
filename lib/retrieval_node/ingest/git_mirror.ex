defmodule RetrievalNode.Ingest.GitMirror do
  @moduledoc """
  Thin, safe facade over local **bare mirror** git repos — the single place git
  is shelled out to (the MCP tool modules never call git directly).

  Safety (design-mcp.md + Phase 6a review). Inputs (`slug`, `path`, `pattern`,
  `ref`, `url`) come from UNTRUSTED MCP callers, so:

    * **No shell** — every call uses `System.cmd/3`'s argument-list form (`grep`
      instead streams via a raw `Port` in the same argument-list form — see
      `grep/3` — to bound memory on a large result set).
    * **No git option injection** — git parses `-`-prefixed operands as flags even
      without a shell. Every `ref`/`sha` is validated (`safe_ref/1`: no leading
      dash, alphanumeric start, no `:`), and `--end-of-options` precedes ref/sha/url
      operands where git supports it (all but `grep`, which relies on validation).
    * **No path/repo traversal** — `Path.safe_relative/1` on the repo slug and on the
      `show` file path.
    * **Transport allowlist** on the clone `url` (blocks `ext::sh -c …` RCE).
    * **Bounded output** — `show` refuses files over `#{5_000_000}` bytes.

  ## GitHub credentials

  With a token for GitHub (`RetrievalNode.GitHub`), every command that contacts
  `https://github.com` gets a git credential helper that answers with it. Git
  asks a helper only once the server has refused an anonymous request, and only
  for the host it is set for, so public repositories never see the token and
  neither does a host GitHub might redirect to. The helper is set with `-c`
  (nothing is written to the mirror's config) and reads the token from the git
  process's environment, where it is put at the moment the process is opened:
  it is never in an argument or a URL, and a crash report doesn't show it.

  Errors surface as `{:error, reason}` tuples so callers need no bare rescue.
  """

  require Logger

  alias RetrievalNode.GitHub
  alias RetrievalNode.Retrieval.Source

  @type repo :: String.t()
  @type reason ::
          :git_not_found
          | :invalid_repo
          | :invalid_path
          | :invalid_ref
          | :invalid_url
          | :file_too_large
          | :git_timeout
          | :output_too_large
          | :git_supervisor_down
          | :empty_repo
          | :no_mirror
          | :unresolved_ref
          | {:github_access, String.t()}
          | {:git, integer(), String.t()}

  # A ref/sha that cannot be mistaken for a git option: alphanumeric start, then
  # word chars / dot / slash / dash. Excludes a leading `-`, `:`, `=`, `~`, `^`,
  # whitespace — so a validated ref can never be `--output=…` / `--open-files-in-pager=…`.
  @ref_re ~r/\A[0-9A-Za-z][0-9A-Za-z._\/-]*\z/
  @allowed_url_schemes ~w(https:// http:// ssh:// git:// file://)
  @max_file_bytes 5_000_000

  # Each git invocation runs in a task under this supervisor (started in
  # RetrievalNode.Application) via async_nolink, so a crashed task reaches
  # Task.yield as {:exit, reason} instead of killing the caller over a link,
  # and a caller that traps exits never gets a stray {:EXIT, pid, :normal}.
  @task_supervisor RetrievalNode.GitTaskSupervisor

  # Root directory holding the `<slug>.git` bare mirrors.
  @spec mirror_root() :: String.t()
  defp mirror_root do
    Application.get_env(
      :retrieval_node,
      :git_mirror_root,
      Path.join(System.tmp_dir!(), "rn-git-mirrors")
    )
  end

  @doc "Absolute path to a repo's bare mirror, or `{:error, :invalid_repo}` on traversal."
  @spec mirror_path(repo) :: {:ok, String.t()} | {:error, :invalid_repo}
  def mirror_path(slug) do
    case Path.safe_relative(slug <> ".git") do
      {:ok, rel} -> {:ok, Path.join(mirror_root(), rel)}
      :error -> {:error, :invalid_repo}
    end
  end

  @doc """
  Ensure a mirror exists and is current: `git clone --mirror` if absent, else
  `git fetch --prune`. `url` must use an allowlisted transport.

  Invariant: after every successful fetch of an existing mirror, the mirror's
  `HEAD` points at the remote's current default branch (so an upstream rename or
  default-branch switch is followed). A remote that advertises no default branch
  (empty repo, detached HEAD) leaves `HEAD` unchanged and still succeeds; a failed
  fetch or HEAD update returns the error.

  A GitHub repository that the token can't read, or that needs one when there is
  none, is `{:error, {:github_access, message}}`, which says what to check.
  """
  @spec ensure_mirror(repo, String.t()) :: {:ok, String.t()} | {:error, reason}
  def ensure_mirror(slug, url) do
    with {:ok, path} <- mirror_path(slug),
         {:ok, safe_url} <- safe_url(url),
         {:ok, _out} <- clone_or_fetch(path, safe_url) do
      {:ok, path}
    end
  end

  # sobelow: `path`/`mirror_root()` are derived via mirror_path/1's
  # Path.safe_relative/1 validation on the caller-supplied slug — see
  # reviews/p6a-security.md.
  # sobelow_skip ["Traversal.FileModule"]
  defp clone_or_fetch(path, url) do
    # Network ops legitimately take much longer than a local object-DB read, so they
    # use the longer network_timeout rather than the short MCP-facing default.
    if File.dir?(path) do
      with {:ok, out} <-
             remote_git(["--git-dir", path, "fetch", "--prune", "origin"], url),
           :ok <- follow_remote_head(path, url) do
        {:ok, out}
      end
    else
      File.mkdir_p!(mirror_root())
      remote_git(["clone", "--mirror", "--end-of-options", url, path], url)
    end
  end

  # Runs a command that contacts the remote at `url`. The token is asked for once, so
  # that a refusal names the one that was used.
  defp remote_git(args, url) do
    credential = if GitHub.https_url?(url), do: GitHub.credential()

    # A function, which doesn't show what it holds when a crash prints the command.
    {:remote, args, fn -> credential end}
    |> git([0], network_timeout())
    |> explain_refusal(url, credential)
  end

  # GitHub's own wording misleads: a token without read access is told "Write
  # access to repository not granted", and a private repository "not found".
  @token_refused ~r/returned error: 40[13]|Repository not found|not granted|Authentication failed|could not read (Username|Password)/
  @login_needed ~r/could not read (Username|Password)/

  defp explain_refusal({:error, {:git, _code, msg}} = error, url, credential) do
    cond do
      not GitHub.https_url?(url) ->
        error

      # Git uses a password in the URL and never asks for the token.
      url_password?(url) ->
        if msg =~ @token_refused,
          do:
            {:error,
             {:github_access,
              "GitHub refused the password in the source's URL for #{repo_path(url)}: " <>
                "fix it, or remove it and set GITHUB_TOKEN (git: #{msg})"}},
          else: error

      msg =~ @token_refused ->
        refused(credential, error, msg, url)

      true ->
        error
    end
  end

  defp explain_refusal(result, _url, _credential), do: result

  defp refused({:env, _token}, _error, msg, url) do
    {:error,
     {:github_access,
      "GitHub refused GITHUB_TOKEN for #{repo_path(url)}: check that the repository " <>
        "exists, and that the token is valid, covers it and has Contents read access " <>
        "(git: #{msg})"}}
  end

  defp refused({:app, _token}, _error, msg, url) do
    {:error,
     {:github_access,
      "GitHub refused the GitHub App for #{repo_path(url)}: check that the repository exists, " <>
        "that the App is installed on it with Contents read access, and that the account " <>
        "connected on the settings page can read it. If no private repository syncs, connect " <>
        "it again (git: #{msg})"}}
  end

  # Tried without a token, which is enough for a public repository.
  defp refused({:error, message}, _error, msg, url),
    do: {:error, {:github_access, "#{repo_path(url)} can't be read: #{message} (git: #{msg})"}}

  defp refused(nil, error, msg, url) do
    if msg =~ @login_needed do
      {:error,
       {:github_access,
        "#{repo_path(url)} is private or does not exist: connect GitHub on the settings page, " <>
          "or set GITHUB_TOKEN to a token with Contents read access to it (git: #{msg})"}}
    else
      error
    end
  end

  defp url_password?(url), do: (URI.parse(url).userinfo || "") =~ ":"

  # Without any user:password@ the URL holds.
  defp repo_path(url), do: "github.com#{URI.parse(url).path}"

  # A mirror fetch updates and prunes branches but never the mirror's own HEAD
  # symref, so a renamed/switched upstream default branch would leave HEAD on a
  # pruned (unresolvable) or stale branch. A remote that advertises no symref
  # (empty repo, detached HEAD) leaves HEAD alone.
  #
  # Every git call here is part of the sync, not an MCP-facing read, so each one
  # runs under network_timeout like the fetch. Only "the remote named no usable
  # branch" is a success that leaves HEAD alone; a git call that could not run
  # (timeout, supervisor down) fails the sync so it retries, rather than
  # reporting success over a stale HEAD.
  defp follow_remote_head(path, url) do
    ls_remote = ["--git-dir", path, "ls-remote", "--symref", "origin", "HEAD"]

    with {:ok, out} <- remote_git(ls_remote, url),
         {:ok, target} <- remote_head_target(out),
         {:ok, current} <- current_head_target(path) do
      point_head(path, target, current)
    else
      :none -> :ok
      {:error, _} = err -> err
    end
  end

  defp point_head(_path, target, target), do: :ok

  defp point_head(path, target, _current) do
    with {:ok, _} <- sync_git(path, ["symbolic-ref", "HEAD", target]), do: :ok
  end

  defp sync_git(path, args), do: git(["--git-dir", path | args], [0], network_timeout())

  # The remote's `ref: refs/heads/<branch>\tHEAD` line. The name is untrusted,
  # but it is only ever passed to `symbolic-ref HEAD <target>` as a positional
  # that starts with `refs/heads/`, so git's own ref-name rules are the right
  # check: safe_ref/1's narrower alphabet would reject legal default branches
  # (`_main`, `rel+1`) and leave HEAD dangling. check-ref-format exits 1 for a
  # malformed name; any other failure is an execution error and propagates.
  defp remote_head_target(ls_remote_out) do
    case Regex.run(~r/^ref: (refs\/heads\/[^\t\n]+)\tHEAD$/m, ls_remote_out,
           capture: :all_but_first
         ) do
      [target] ->
        case git(["check-ref-format", target], [0], network_timeout()) do
          {:ok, _} -> {:ok, target}
          {:error, {:git, 1, _}} -> :none
          {:error, _} = err -> err
        end

      _ ->
        :none
    end
  end

  # `nil` for a detached HEAD (symbolic-ref exits non-zero: not a symbolic ref),
  # which then gets repointed like any other mismatch.
  defp current_head_target(path) do
    case sync_git(path, ["symbolic-ref", "HEAD"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, {:git, _code, _out}} -> {:ok, nil}
      {:error, _} = err -> err
    end
  end

  @doc """
  Resolve a ref (default HEAD) to its commit sha. A brand-new repo with no
  commits yet has no `HEAD` to resolve — `rev-parse --verify HEAD` exits 128 on
  that unborn-branch state, which is a normal, deterministic outcome (not a git
  failure) so it's classified separately as `{:error, :empty_repo}` rather than
  the raw `{:git, 128, _}` tuple, letting callers no-op instead of retrying
  forever. Only checked for the default `ref == "HEAD"` case — an explicit,
  unresolvable custom ref against a non-empty repo is still a plain git error.
  """
  @spec head_sha(repo, String.t()) :: {:ok, String.t()} | {:error, reason}
  def head_sha(slug, ref \\ "HEAD") do
    with {:ok, ref} <- safe_ref(ref),
         {:ok, path} <- mirror_path(slug) do
      # `--verify` makes rev-parse emit only the resolved sha (plain rev-parse
      # echoes the --end-of-options token itself).
      case git(["--git-dir", path, "rev-parse", "--verify", "--end-of-options", ref]) do
        {:ok, out} -> {:ok, String.trim(out)}
        {:error, {:git, _code, _msg} = reason} -> unresolvable_head(path, ref, reason)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp unresolvable_head(path, "HEAD", reason) do
    if empty_repo?(path), do: {:error, :empty_repo}, else: {:error, reason}
  end

  defp unresolvable_head(_path, _ref, reason), do: {:error, reason}

  # Robust "is this repo empty" probe: `--count --all` over every ref (not just
  # HEAD) is 0 only when the object DB genuinely has no commits reachable from
  # anywhere — a repo with commits on some other branch but a detached/missing
  # HEAD is a different (still-erroring) situation, not this one.
  defp empty_repo?(path) do
    case git(["--git-dir", path, "rev-list", "--count", "--all"]) do
      {:ok, out} -> String.trim(out) == "0"
      _ -> false
    end
  end

  @doc """
  Files changed between two shas. With `old_sha == nil` (first sync) returns every
  file at `new_sha` (`ls-tree`); otherwise the `diff --raw` between them.

  Both variants are **blob-only**: a gitlink entry (a submodule reference, mode
  `160000`) points at a commit object in a different repo entirely, not a blob in
  this one — `show/3` has nothing to read there (`git show HEAD:<path>` exits
  non-zero). `ls-tree`'s type column and `diff --raw`'s mode columns are what let
  us tell a gitlink from a real file (`--name-only`/`--name-status` alone can't),
  so submodules are filtered out here, before any caller ever tries to fetch one.

  Paths are as git has them, not as it quotes them. One that is not UTF-8 can't be
  stored, and is logged and left out.
  """
  @spec changed_files(repo, String.t() | nil, String.t()) ::
          {:ok, [String.t()]} | {:error, reason}
  def changed_files(slug, nil, new_sha) do
    with {:ok, new_sha} <- safe_ref(new_sha),
         {:ok, path} <- mirror_path(slug),
         {:ok, out} <- git(["--git-dir", path, "ls-tree", "-r", "--end-of-options", new_sha]) do
      {:ok, out |> lines() |> parse_ls_tree() |> Enum.filter(&storable?/1)}
    end
  end

  def changed_files(slug, old_sha, new_sha) do
    with {:ok, entries} <- diff_raw_entries(slug, old_sha, new_sha) do
      {:ok, entries |> Enum.map(&entry_path/1) |> Enum.filter(&storable?/1)}
    end
  end

  @doc """
  Like `changed_files/3` but tags each path with its change status so callers can
  tell a **true deletion** from a still-present file. First sync (`old_sha == nil`)
  is every file as `:added`; otherwise `diff --raw` (a rename `R` becomes
  `:deleted` old + `:added` new, a copy `C` becomes `:added` new). Gitlink
  (submodule) entries are filtered out — see `changed_files/3`.
  """
  @spec changed_entries(repo, String.t() | nil, String.t()) ::
          {:ok, [{:added | :modified | :deleted, String.t()}]} | {:error, reason}
  def changed_entries(slug, nil, new_sha) do
    with {:ok, files} <- changed_files(slug, nil, new_sha) do
      {:ok, Enum.map(files, &{:added, &1})}
    end
  end

  def changed_entries(slug, old_sha, new_sha) do
    with {:ok, entries} <- diff_raw_entries(slug, old_sha, new_sha) do
      {:ok, for(e <- entries, {_, path} = entry <- entry_statuses(e), storable?(path), do: entry)}
    end
  end

  defp diff_raw_entries(slug, old_sha, new_sha) do
    with {:ok, old_sha} <- safe_ref(old_sha),
         {:ok, new_sha} <- safe_ref(new_sha),
         {:ok, path} <- mirror_path(slug),
         {:ok, out} <-
           git(["--git-dir", path, "diff", "--raw", "--end-of-options", old_sha, new_sha]) do
      {:ok, parse_diff_raw(lines(out))}
    end
  end

  # ls-tree (no --name-only) line: `<mode> <type> <sha>\t<path>`. `-r` already
  # recurses into subtrees, so the only types seen are `blob` (a real file) and
  # `commit` (a gitlink/submodule) — never `tree`.
  defp parse_ls_tree(lines) do
    Enum.flat_map(lines, &ls_tree_line/1)
  end

  defp ls_tree_line(line) do
    case String.split(line, "\t") do
      [meta, path] -> ls_tree_entry(meta, path)
      _ -> []
    end
  end

  defp ls_tree_entry(meta, path) do
    case String.split(meta, " ", trim: true) do
      [_mode, "blob", _sha] -> [unquoted(path)]
      _ -> []
    end
  end

  # --raw line: `:<old_mode> <new_mode> <old_sha> <new_sha> <status>[score]\t<path>`
  # (rename/copy: a second `\t<new_path>` column). Entries where either mode is a
  # gitlink (160000) are dropped outright — on either side of a rename/copy too,
  # since a "submodule renamed to submodule" is still nothing `show/3` can read.
  defp parse_diff_raw(lines) do
    Enum.flat_map(lines, fn line ->
      case String.split(line, "\t") do
        [meta, path] -> raw_entry(meta, unquoted(path), unquoted(path))
        [meta, old_path, new_path] -> raw_entry(meta, unquoted(old_path), unquoted(new_path))
        _ -> []
      end
    end)
  end

  # git puts a name with a quote, a backslash, a control character or a byte beyond ASCII
  # in quotes and escapes these. `-z` would do without, but a warning, which is printed
  # into the same output, could then not be told from the entry after it.
  @escapes %{
    "a" => "\a",
    "b" => "\b",
    "t" => "\t",
    "n" => "\n",
    "v" => "\v",
    "f" => "\f",
    "r" => "\r"
  }

  defp unquoted("\"" <> quoted) do
    Regex.replace(~r/\\([0-7]{3}|.)/, String.replace_suffix(quoted, "\"", ""), fn
      _, <<_, _, _>> = octal -> <<String.to_integer(octal, 8)>>
      _, char -> Map.get(@escapes, char, char)
    end)
  end

  defp unquoted(path), do: path

  # git allows any byte but NUL in a name, Postgres and JSON only UTF-8.
  defp storable?(path) do
    valid? = String.valid?(path)
    if not valid?, do: Logger.warning("skipping a file whose name is not UTF-8: #{inspect(path)}")
    valid?
  end

  defp raw_entry(meta, old_path, new_path) do
    case meta |> String.trim_leading(":") |> String.split(" ", trim: true) do
      [old_mode, new_mode, _old_sha, _new_sha, status] ->
        if old_mode == "160000" or new_mode == "160000" do
          []
        else
          [{status, old_path, new_path}]
        end

      _ ->
        []
    end
  end

  # D has no "new" side to point at; every other status (A/M/R/C) reports the
  # current (new) path — matching plain `diff --name-only`'s behavior for renames
  # (only the new path is listed).
  defp entry_path({"D", old_path, _new_path}), do: old_path
  defp entry_path({_status, _old_path, new_path}), do: new_path

  defp entry_statuses({"D", old_path, _new_path}), do: [{:deleted, old_path}]

  defp entry_statuses({<<"R", _::binary>>, old_path, new_path}),
    do: [{:deleted, old_path}, {:added, new_path}]

  defp entry_statuses({<<"C", _::binary>>, _old_path, new_path}), do: [{:added, new_path}]
  defp entry_statuses({_status, _old_path, new_path}), do: [{:modified, new_path}]

  # A message can have any size, and any byte but NUL. Of a long subject the middle goes:
  # a squash merge has its number at the end. git counts columns, and a line break has
  # none, hence a limit in bytes as well.
  @log_max_bytes 20_000_000
  @log_format "--format=%<(1000,mtrunc)%s%x00%<(500,trunc)%b%x00"

  @doc """
  The first-parent commits that `commit` has and none of `others`, latest first, at most
  `max`, each with its subject and the beginning of its body. A merged branch is its
  merge commit, not the commits it brought in. `:output_too_large` beyond 20 MB.
  """
  @spec log(repo, String.t(), [String.t()], pos_integer()) ::
          {:ok, [%{subject: String.t(), body: String.t()}]} | {:error, reason}
  def log(slug, commit, others, max) do
    args = ["log", "--first-parent", "--max-count=#{max}", @log_format]

    with [] <- Enum.reject([commit | others], &match?({:ok, _}, safe_ref(&1))),
         {:ok, path} <- mirror_path(slug),
         revisions = [commit | Enum.map(others, &"^#{&1}")],
         {:ok, out} <-
           git(
             ["--git-dir", path | args] ++ ["--end-of-options" | revisions],
             [0],
             history_timeout(),
             @log_max_bytes
           ) do
      # It can be in any encoding too.
      fields = out |> String.replace_invalid() |> String.split("\0") |> Enum.map(&String.trim/1)

      {:ok,
       for([subject, body] <- Enum.chunk_every(fields, 2), do: %{subject: subject, body: body})}
    else
      {:error, _} = error -> error
      _unsafe -> {:error, :invalid_ref}
    end
  end

  @doc "Whether there is a mirror, also one without a branch, where `head_sha/2` fails."
  @spec mirrored(repo) :: :ok | {:error, reason}
  def mirrored(slug) do
    with {:ok, path} <- mirror_path(slug),
         {:ok, _} <- git(["--git-dir", path, "rev-parse", "--git-dir"]) do
      :ok
    else
      {:error, {:git, _, _}} -> {:error, :no_mirror}
      error -> error
    end
  end

  @doc "Whether the mirror has the object `sha`."
  @spec has_object?(repo, String.t()) :: {:ok, boolean()} | {:error, reason}
  def has_object?(slug, sha), do: yes_or_no(slug, ["cat-file", "-e"], [sha])

  # Git says no with exit status 1.
  defp yes_or_no(slug, args, shas) do
    with {:ok, path} <- mirror_path(slug),
         true <- Enum.all?(shas, &match?({:ok, _}, safe_ref(&1))) do
      case git(["--git-dir", path | args] ++ shas, [0], history_timeout()) do
        {:ok, _} -> {:ok, true}
        {:error, {:git, 1, _}} -> {:ok, false}
        error -> error
      end
    else
      false -> {:error, :invalid_ref}
      error -> error
    end
  end

  @doc """
  Those of `commits` that `commit`, which the mirror has, contains. One command finds
  those that have a tag. One can be without, as a tag may be made after its commit was
  fetched: these, normally few, are looked at one by one.
  """
  @spec contained(repo, String.t(), [String.t()]) ::
          {:ok, MapSet.t(String.t())} | {:error, reason}
  def contained(slug, commit, commits) do
    with {:ok, commit} <- safe_ref(commit),
         {:ok, path} <- mirror_path(slug),
         {:ok, before} <- tagged(path, []),
         {:ok, contained} <- tagged(path, ["--merged=#{commit}"]),
         {:ok, later} <- tagged(path, []) do
      # A fetch that runs meanwhile, one at most, can remove or move a tag. What had one
      # before and after had it in between, so that not being in `contained` is a no.
      tagged = MapSet.intersection(before, later)
      untagged = commits |> Enum.uniq() |> Enum.reject(&MapSet.member?(tagged, &1))
      add_ancestors(slug, commit, untagged, contained)
    end
  end

  defp add_ancestors(_slug, _commit, [], contained), do: {:ok, contained}

  defp add_ancestors(slug, commit, [other | others], contained) do
    case ancestor?(slug, other, commit) do
      {:ok, true} -> add_ancestors(slug, commit, others, MapSet.put(contained, other))
      {:ok, false} -> add_ancestors(slug, commit, others, contained)
      error -> error
    end
  end

  # No if the mirror doesn't have it: it has all that `commit` contains.
  defp ancestor?(slug, other, commit) do
    with {:ok, true} <- has_object?(slug, other),
         do: yes_or_no(slug, ["merge-base", "--is-ancestor"], [other, commit])
  end

  # An annotated tag is an object of its own, `*` is what it points to.
  defp tagged(path, options) do
    args = ["for-each-ref", "--format=%(objectname) %(*objectname)" | options]

    command = ["--git-dir", path | args] ++ ["refs/tags"]

    with {:ok, out} <- git(command, [0], history_timeout()),
         do: {:ok, MapSet.new(String.split(out))}
  end

  @doc "Return a file's exact bytes at `ref` (default HEAD). The sole full-content path."
  @spec show(repo, String.t(), String.t()) :: {:ok, String.t()} | {:error, reason}
  def show(slug, path, ref \\ "HEAD") do
    with {:ok, ref} <- safe_ref(ref),
         {:ok, safe} <- safe_path(path),
         {:ok, gitdir} <- mirror_path(slug),
         :ok <- check_size(gitdir, "#{ref}:#{safe}") do
      git(["--git-dir", gitdir, "show", "--end-of-options", "#{ref}:#{safe}"])
    end
  end

  @doc """
  Grep a repo at `ref` (default HEAD). Returns `{:ok, matches, truncated?}` where
  `matches` is `[%{repo, path, line, text}]`. Exit 1 (no matches) is a normal
  empty result. `-I` skips binary files.

  Output is streamed through a raw `Port` rather than buffered via `System.cmd`:
  `System.cmd`'s `into:` can't abort a `Collectable` mid-stream, so a common
  pattern across a big repo could spike memory well before the MCP tool layer's
  aggregate cap ever sees it. Collection stops early once `grep_max_bytes` or
  `grep_max_matches` (both config-overridable) is exceeded; `Port.close/1` alone
  only detaches Erlang from the pipe — git keeps walking the tree until its next
  stdout write hits SIGPIPE, which can lag arbitrarily, so the underlying OS
  process is also sent `SIGKILL` directly (see `kill_os_pid/1`). Only *complete*
  `<ref>:<path>\\0<lineno>\\0<text>` records — never one cut mid-write by the
  budget — are parsed; `truncated?` is `true` whenever that happened.
  """
  # Per-file match cap (`-m`) so one huge file can't dump unbounded output; the tool
  # layer caps the aggregate across repos too.
  @grep_max_per_file 100

  # Streaming budgets for a single grep/3 call. `grep_max_matches` defaults to the
  # MCP tool layer's own aggregate cap (RetrievalNode.MCP.Tools.Grep's @max_matches)
  # — a single repo's grep has no reason to buffer more than the tool layer will
  # ever keep. Budgets are checked between Port chunks (not mid-chunk), so the
  # actual bytes/matches collected before stopping can run a bit over either
  # number; that's fine — the tool layer applies its own hard `Enum.take` cap.
  @default_grep_max_bytes 1_000_000
  @default_grep_max_matches 500
  @grep_ok_codes [0, 1]

  @spec grep(repo, String.t(), String.t()) ::
          {:ok, [map()], boolean()} | {:error, reason}
  def grep(slug, pattern, ref \\ "HEAD") do
    # git grep doesn't accept --end-of-options; the validated ref (no leading dash)
    # is what prevents it being read as an option, and `-e` guards the pattern.
    # `-z` NUL-delimits fields so a `:` in a file path can't corrupt parsing.
    with {:ok, ref} <- safe_ref(ref),
         {:ok, gitdir} <- mirror_path(slug),
         {:ok, git} <- find_git() do
      args = ["--git-dir", gitdir, "grep", "-n", "-I", "-z", "-m", "#{@grep_max_per_file}"]

      case run_grep(git, args ++ ["-e", pattern, ref]) do
        {:ok, out, truncated?} -> {:ok, parse_grep(slug, ref, out), truncated?}
        {:error, {:git, _, _}} = error -> classify_grep_failure(gitdir, ref, error)
        {:error, _} = error -> error
      end
    end
  end

  # A bad pattern and an unresolvable ref both exit 128, so only probing the ref
  # tells them apart. Runs on the failure path only.
  defp classify_grep_failure(gitdir, ref, error) do
    case git(["--git-dir", gitdir, "rev-parse", "--verify", "--quiet", "#{ref}^{tree}"]) do
      {:ok, _} -> error
      {:error, {:git, _, _}} -> {:error, :unresolved_ref}
      {:error, _} = probe_error -> probe_error
    end
  end

  # --- internals ---

  # Hard ceiling on a single git invocation. A pathological pattern/tree can make git
  # run unbounded; without this the caller (and the MCP session process) would hang.
  # On timeout the task is killed (closing the port) and the underlying OS process is
  # explicitly SIGKILLed (see kill_os_pid/1) — Port.close/1 alone doesn't signal it,
  # and git only dies on its next stdout write (SIGPIPE), which can lag arbitrarily.
  # The default is short (bounds the untrusted MCP-facing grep/show); network ops
  # (clone/fetch) pass `network_timeout/0`, which is legitimately slow. Both are
  # config-overridable.
  @default_git_timeout :timer.seconds(20)
  @default_git_network_timeout :timer.minutes(10)

  defp default_timeout,
    do: Application.get_env(:retrieval_node, :git_timeout_ms, @default_git_timeout)

  defp network_timeout,
    do:
      Application.get_env(:retrieval_node, :git_network_timeout_ms, @default_git_network_timeout)

  # For a walk through the history of a big repository, which a sync job makes for many
  # releases: if each took longer, the job would be killed before it saved any.
  defp history_timeout, do: min(network_timeout(), :timer.minutes(1))

  # `max_bytes` bounds the output, which is held in memory. Any number is less than
  # `:infinity`.
  defp git(args, ok_codes \\ [0], timeout \\ default_timeout(), max_bytes \\ :infinity) do
    with {:ok, git} <- find_git(), do: run_git(git, args, ok_codes, timeout, max_bytes)
  end

  defp find_git do
    case System.find_executable("git") do
      nil -> {:error, :git_not_found}
      git -> {:ok, git}
    end
  end

  # Shared by run_git/5 (buffered) and run_grep/2 (streaming): opens git as a raw
  # Port and captures its OS pid so an early-termination path (grep budget, or a
  # git_timeout on either) can SIGKILL the process directly — see the module doc
  # / @default_git_timeout comment for why Port.close/1 alone isn't enough.
  defp open_git_port(git, command) do
    {args, env} = command_args_env(command)

    port =
      try do
        Port.open({:spawn_executable, git}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          :stderr_to_stdout,
          args: args,
          env: env
        ])
      rescue
        # Its stacktrace holds these options, token included, and would be logged
        # with the task's crash report.
        error -> exit({:git_not_started, Exception.message(error)})
      end

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    {port, os_pid}
  end

  # A command that contacts a remote must fail instead of prompting, which would
  # hang on a terminal until the timeout, and must fail in English, which
  # explain_refusal/3 reads. github.com also gets the token (see the moduledoc).
  # An empty GIT_ASKPASS also turns off core.askPass dialogs. ssh asks for itself
  # (key passphrase, password, unknown host): send all of its prompts to a program
  # that refuses. GIT_SSH_COMMAND could too, but would replace the operator's own.
  @remote_env [
    {~c"GIT_TERMINAL_PROMPT", ~c"0"},
    {~c"GIT_ASKPASS", ~c""},
    {~c"SSH_ASKPASS", ~c"false"},
    {~c"SSH_ASKPASS_REQUIRE", ~c"force"},
    {~c"LC_ALL", ~c"C"}
  ]

  # The empty helper drops the ones configured elsewhere for github.com, which
  # git would ask first.
  @credential_key "credential.https://github.com.helper"
  @credential_helper ~S"""
  !f() { if test "$1" = get; then printf 'username=x-access-token\npassword=%s\n' "$RN_GITHUB_TOKEN"; fi; }; f
  """
  @credential_args [
    "-c",
    "#{@credential_key}=",
    "-c",
    "#{@credential_key}=#{String.trim(@credential_helper)}"
  ]

  defp command_args_env({:remote, args, credential}) do
    case credential.() do
      {source, token} when source in [:app, :env] ->
        env = [{~c"RN_GITHUB_TOKEN", String.to_charlist(token)} | @remote_env]
        {@credential_args ++ args, env}

      _ ->
        {args, @remote_env}
    end
  end

  defp command_args_env(args), do: {args, []}

  # git_task/6 sends `{:git_os_pid, ref, os_pid}` to the caller right after
  # opening its port — before doing any further work — so it's
  # already in the mailbox by the time Task.yield/2 returns, whichever branch it
  # returns on. `ref` (made fresh per call) is what keeps this from ever matching
  # a message left over from some other concurrent git op the same process
  # happens to be running.
  defp flush_os_pid_message(ref) do
    receive do
      {:git_os_pid, ^ref, _os_pid} -> :ok
    after
      0 -> :ok
    end
  end

  # Timeout counterpart to flush_os_pid_message/1: same drain, but kills what it
  # finds. The `after 100` is a safety margin, not something normal runs rely on
  # — with a non-trivial timeout the message is long since delivered by the time
  # we get here. With a near-zero timeout (see the "timeouts are per-command"
  # test) the port may not have even spawned yet; os_pid is then `nil` and
  # kill_os_pid/1 is a no-op.
  defp kill_pending_os_pid(ref) do
    receive do
      {:git_os_pid, ^ref, os_pid} -> kill_os_pid(os_pid)
    after
      100 -> :ok
    end
  end

  # os_pid comes straight from Port.info/2, never from attacker input, so there's
  # no shell/argument-injection surface here; a failed/nonzero kill (pid already
  # exited, or we lost the race) is a no-op we deliberately ignore.
  # sobelow_skip ["CI.System"]
  defp kill_os_pid(nil), do: :ok

  defp kill_os_pid(os_pid) do
    System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  # sobelow: argument-list Port.open only (no shell); every ref/sha/url operand
  # is validated by safe_ref/1 or safe_url/1 before reaching git/4 — see
  # reviews/p6a-security.md and reviews/p7-security.md.
  # sobelow_skip ["CI.System"]
  defp run_git(git, args, ok_codes, timeout, max_bytes) do
    case run_git_task(git, args, timeout, fn port, os_pid, guard ->
           collect_git(port, os_pid, guard, [], max_bytes)
         end) do
      {:ok, :too_large} ->
        {:error, :output_too_large}

      {:ok, {out, code}} ->
        if code in ok_codes, do: {:ok, out}, else: {:error, {:git, code, message(args, out)}}

      {:error, _} = error ->
        error
    end
  end

  # What a failed command says, which callers log and Oban keeps. One that reads the
  # mirror may have printed files, commit messages or names before it failed, secrets
  # included, so only its name is told. One that contacts the remote prints none of it,
  # but git leaves some passwords in the urls it prints: one with a slash in it, or a
  # token given as the user name.
  defp message({:remote, _args, _credential}, out),
    do: out |> String.trim() |> Source.hide_password()

  defp message(["--git-dir", _path, command | _], _out), do: withheld(command)
  defp message([command | _], _out), do: withheld(command)

  defp withheld(command), do: "git #{command} failed (output withheld)"

  # `grep`'s streaming counterpart to `run_git/5`. Same task wrapper, but the
  # task body reads the Port itself (via grep_receive/6) instead of buffering to
  # completion, so it can also stop early — and SIGKILL — on a byte/match budget.
  defp run_grep(git, args) do
    case run_git_task(git, args, default_timeout(), fn port, os_pid, guard ->
           grep_receive(port, os_pid, guard, [], 0, 0)
         end) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end

  # Runs one git command in a task under @task_supervisor and waits up to
  # `timeout` for `reader`'s result.
  #
  # Cleanup is owned on BOTH sides, because async_nolink decouples the task's
  # lifetime from the caller's:
  #   * caller side: on timeout (yield -> nil) or task crash ({:exit, _}) the
  #     caller kills the task (closing the port) and explicitly SIGKILLs the OS
  #     process — closing the port alone doesn't terminate git promptly enough
  #     (see grep/3 doc and @default_git_timeout above);
  #   * task side: the task monitors the caller and enforces the same deadline
  #     itself (collect_git/5, grep_receive/6), so if the caller dies mid-call
  #     — where nobody is left to run the caller-side cleanup — the task still
  #     closes the port, SIGKILLs git and exits, keeping git bounded by timeout.
  defp run_git_task(git, args, timeout, reader) do
    caller = self()
    ref = make_ref()

    with {:ok, task} <-
           start_git_task(fn -> git_task(git, args, caller, ref, timeout, reader) end) do
      case Task.yield(task, timeout) do
        {:ok, result} ->
          flush_os_pid_message(ref)
          {:ok, result}

        _ ->
          Task.shutdown(task, :brutal_kill)
          kill_pending_os_pid(ref)
          {:error, :git_timeout}
      end
    end
  end

  # If the supervisor is absent — never started, or mid-restart under the
  # application's :one_for_one strategy — async_nolink exits :noproc in THIS
  # process, before any task exists for Task.yield to isolate. Catch it at the
  # source (same idiom as Chunking.TreeSitterImpl.start_task/1) so the caller
  # still gets an error tuple.
  defp start_git_task(fun) do
    {:ok, Task.Supervisor.async_nolink(@task_supervisor, fun)}
  catch
    :exit, {:noproc, _} -> {:error, :git_supervisor_down}
  end

  defp git_task(git, args, caller, ref, timeout, reader) do
    guard = %{
      caller_mref: Process.monitor(caller),
      deadline: System.monotonic_time(:millisecond) + timeout
    }

    {port, os_pid} = open_git_port(git, args)
    send(caller, {:git_os_pid, ref, os_pid})
    reader.(port, os_pid, guard)
  end

  # Task-side cleanup for a caller that died or a deadline that passed: nobody
  # is waiting for a result, so release the port, SIGKILL git, and exit :normal
  # (a :temporary task exiting normally logs nothing).
  defp abandon_git(port, os_pid) do
    close_port(port)
    kill_os_pid(os_pid)
    exit(:normal)
  end

  # It is closed already if git has just ended, with its last output still unread.
  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  defp remaining_ms(%{deadline: deadline}),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Buffers git's output to completion (the non-streaming counterpart to
  # grep_receive/6), bailing out via abandon_git/2 on caller death or deadline.
  defp collect_git(port, os_pid, %{caller_mref: mref} = guard, chunks, left) do
    receive do
      {^port, {:data, chunk}} when byte_size(chunk) > left ->
        close_port(port)
        kill_os_pid(os_pid)
        :too_large

      {^port, {:data, chunk}} ->
        left = if left == :infinity, do: left, else: left - byte_size(chunk)
        collect_git(port, os_pid, guard, [chunk | chunks], left)

      {^port, {:exit_status, status}} ->
        {raw_output(chunks), status}

      {:DOWN, ^mref, :process, _, _} ->
        abandon_git(port, os_pid)
    after
      remaining_ms(guard) -> abandon_git(port, os_pid)
    end
  end

  defp grep_receive(
         port,
         os_pid,
         %{caller_mref: mref} = guard,
         chunks,
         total_bytes,
         total_matches
       ) do
    receive do
      {^port, {:data, chunk}} ->
        total_bytes = total_bytes + byte_size(chunk)
        total_matches = total_matches + count_newlines(chunk)
        chunks = [chunk | chunks]

        if total_bytes >= grep_max_bytes() or total_matches >= grep_max_matches() do
          # No exit_status will arrive for a port we closed ourselves — that's
          # expected, not an error: report OK + truncated with what we have.
          # Port.close/1 only detaches Erlang from the pipe; git keeps walking
          # the tree until its next stdout write hits SIGPIPE (which can lag
          # arbitrarily), so SIGKILL the OS process directly too. Killing right
          # here, at the moment we decide to stop, means os_pid still names the
          # git process we're abandoning — pid reuse is not a practical race.
          close_port(port)
          kill_os_pid(os_pid)
          {:ok, complete_records(chunks), true}
        else
          grep_receive(port, os_pid, guard, chunks, total_bytes, total_matches)
        end

      {^port, {:exit_status, status}} ->
        if status in @grep_ok_codes do
          {:ok, complete_records(chunks), false}
        else
          {:error, {:git, status, withheld("grep")}}
        end

      {:DOWN, ^mref, :process, _, _} ->
        abandon_git(port, os_pid)
    after
      remaining_ms(guard) -> abandon_git(port, os_pid)
    end
  end

  defp grep_max_bytes,
    do: Application.get_env(:retrieval_node, :grep_max_bytes, @default_grep_max_bytes)

  defp grep_max_matches,
    do: Application.get_env(:retrieval_node, :grep_max_matches, @default_grep_max_matches)

  defp count_newlines(chunk), do: chunk |> :binary.matches("\n") |> length()

  defp raw_output(chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  # Drop a trailing partial `<ref>:<path>\0<lineno>\0<text>` record: the budget can
  # cut a chunk mid-record, so only bytes up to (and including) the last complete
  # record's `\n` are safe to hand to parse_grep/3.
  defp complete_records(chunks) do
    raw = raw_output(chunks)

    case :binary.matches(raw, "\n") do
      [] -> ""
      matches -> binary_part(raw, 0, elem(List.last(matches), 0) + 1)
    end
  end

  defp safe_ref(ref) when is_binary(ref) do
    if Regex.match?(@ref_re, ref), do: {:ok, ref}, else: {:error, :invalid_ref}
  end

  defp safe_ref(_), do: {:error, :invalid_ref}

  defp safe_path(path) do
    case Path.safe_relative(path) do
      {:ok, rel} -> {:ok, rel}
      :error -> {:error, :invalid_path}
    end
  end

  # Allowlist clone transports; reject `-`-prefixed and `::` (git ext/transport
  # helpers like `ext::sh -c …`, which are an RCE vector).
  defp safe_url(url) when is_binary(url) do
    cond do
      String.starts_with?(url, "-") -> {:error, :invalid_url}
      # `helper::address` runs git-remote-helper. Not the `::` of an IPv6 address.
      String.match?(url, ~r{\A[^/@]*::}) -> {:error, :invalid_url}
      String.match?(url, ~r/[[:cntrl:]]/) -> {:error, :invalid_url}
      scp_like?(url) -> {:ok, url}
      not Enum.any?(@allowed_url_schemes, &String.starts_with?(url, &1)) -> {:error, :invalid_url}
      # Git would name the url in its error.
      not Source.host?(url) -> {:error, :invalid_url}
      true -> {:ok, url}
    end
  end

  defp safe_url(_), do: {:error, :invalid_url}

  defp scp_like?(url), do: Regex.match?(~r/\A[\w.-]+@[\w.-]+:/, url)

  # Refuse to buffer an oversized blob into memory (`git show` has no size limit).
  defp check_size(gitdir, object) do
    case git(["--git-dir", gitdir, "cat-file", "-s", "--end-of-options", object]) do
      {:ok, out} ->
        case Integer.parse(String.trim(out)) do
          {size, _} when size > @max_file_bytes -> {:error, :file_too_large}
          _ -> :ok
        end

      # A missing object/ref here surfaces as the same git error from `show`.
      {:error, _} ->
        :ok
    end
  end

  defp lines(out), do: String.split(out, "\n", trim: true)

  # With `-z`, each record is `<ref>:<path>\0<lineno>\0<text>` (records still \n-
  # separated). NUL field separators mean a `:` anywhere in <path> is safe. Fall
  # through to [] on any record that doesn't parse rather than raising, honoring the
  # "always {:ok, _} | {:error, _}" contract.
  defp parse_grep(slug, ref, out) do
    prefix = ref <> ":"

    out
    |> lines()
    |> Enum.flat_map(fn record ->
      with stripped <- String.replace_prefix(record, prefix, ""),
           [path, line_no, text] <- String.split(stripped, "\0", parts: 3),
           {n, ""} <- Integer.parse(line_no) do
        [%{repo: slug, path: path, line: n, text: text}]
      else
        _ -> []
      end
    end)
  end
end
