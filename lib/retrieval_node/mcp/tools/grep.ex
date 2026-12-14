defmodule RetrievalNode.MCP.Tools.Grep do
  @moduledoc """
  Literal/regex grep across an indexed git repo's tracked files at HEAD. With no
  `repo`, greps every indexed git repo concurrently (results in repo order) and skips
  any repo whose HEAD does not resolve, listing it under `skipped`. Returns
  `%{matches: [{repo, path, line, text}], truncated: bool, skipped: [{repo, reason}]}`.
  """
  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias RetrievalNode.Ingest
  alias RetrievalNode.Ingest.GitMirror

  # Aggregate cap across repos (GitMirror bounds per-file). Keeps a broad pattern on
  # an unauthenticated endpoint from buffering/returning the whole codebase.
  @max_matches 500

  # Concurrent repo greps per call. Each is one git process.
  @max_concurrency 8
  @git_task_supervisor RetrievalNode.GitTaskSupervisor

  # Match-everything patterns that would dump the codebase — rejected outright.
  @blocked_patterns ["", ".", ".*", ".+", ".*.*"]

  schema do
    field(:pattern, :string, required: true, description: "git grep pattern (POSIX regex)")

    field(:repo, :string,
      description:
        "Repo slug to search; omit to search all indexed repos (repos with no resolvable HEAD are skipped)"
    )
  end

  @impl true
  def execute(%{pattern: pattern} = params, frame) do
    if String.trim(pattern) in @blocked_patterns do
      reply_error("pattern is too broad — provide a more specific pattern", frame)
    else
      run(pattern, Map.get(params, :repo), frame)
    end
  end

  defp run(pattern, repo, frame) do
    with {:ok, slugs} <- slugs(repo),
         {:ok, matches, truncated?, skipped} <- grep_all(slugs, pattern, is_nil(repo)) do
      payload = %{matches: matches, truncated: truncated?, skipped: skipped}
      {:reply, Response.json(Response.tool(), payload), frame}
    else
      {:error, reason} -> reply_error(format_error(reason), frame)
    end
  end

  defp slugs(nil), do: {:ok, Ingest.git_repo_slugs()}

  defp slugs(repo) do
    with {:ok, slug} <- Ingest.resolve_git_repo(repo), do: {:ok, [slug]}
  end

  # Greps repos concurrently but consumes results in repo order, so output order and
  # cap semantics match a sequential walk. Halts on the first fatal error (so an
  # invalid pattern or a timeout fails fast instead of repeating per repo) and once
  # the aggregate cap is reached. Halting the reduce shuts the stream down, which
  # kills every in-flight worker; each worker's git task monitors it (see
  # GitMirror.run_git_task/4) and SIGKILLs its git process.
  #
  # `async_stream_nolink` so a crashing worker arrives as an `{:exit, _}` element
  # (reported as an error) instead of taking down the calling MCP session. Workers
  # only run git — no DB connections — so concurrency is bounded by CPU/IO alone.
  #
  # Per-repo lists are prepended (O(1)) with a running count and flattened once at
  # the end. `truncated?` is true iff we halted at the cap, or GitMirror.grep/3
  # truncated a repo's own output (conservative on the exactly-cap boundary).
  # With `skip_unresolved?`, a repo whose HEAD does not resolve is reported in
  # `skipped` rather than failing the call.
  defp grep_all(slugs, pattern, skip_unresolved?) do
    @git_task_supervisor
    |> Task.Supervisor.async_stream_nolink(
      slugs,
      fn slug -> {slug, GitMirror.grep(slug, pattern)} end,
      max_concurrency: @max_concurrency,
      timeout: :infinity,
      zip_input_on_exit: true
    )
    |> Enum.reduce_while({[], 0, false, []}, &grep_reduce(&1, &2, skip_unresolved?))
    |> case do
      {:error, reason} ->
        {:error, reason}

      {:capped, chunks, _truncated?, skipped} ->
        {:ok, flatten_take(chunks), true, Enum.reverse(skipped)}

      {chunks, _count, truncated?, skipped} ->
        {:ok, flatten_take(chunks), truncated?, Enum.reverse(skipped)}
    end
  end

  defp grep_reduce({:ok, {_slug, {:ok, matches, repo_truncated?}}}, acc, _skip?) do
    {chunks, count, truncated?, skipped} = acc
    accumulate(matches, chunks, count, truncated? or repo_truncated?, skipped)
  end

  defp grep_reduce({:ok, {slug, {:error, :unresolved_ref}}}, acc, true) do
    {chunks, count, truncated?, skipped} = acc
    skipped = [%{repo: slug, reason: "no resolvable HEAD"} | skipped]
    {:cont, {chunks, count, truncated?, skipped}}
  end

  defp grep_reduce({:ok, {_slug, {:error, reason}}}, _acc, _skip?), do: {:halt, {:error, reason}}

  defp grep_reduce({:exit, {_slug, reason}}, _acc, _skip?),
    do: {:halt, {:error, {:worker_exit, reason}}}

  # Prepend this repo's matches (O(1)) and halt once the aggregate cap is reached.
  defp accumulate(matches, chunks, count, truncated?, skipped) do
    count = count + length(matches)
    chunks = [matches | chunks]

    if count >= @max_matches,
      do: {:halt, {:capped, chunks, truncated?, skipped}},
      else: {:cont, {chunks, count, truncated?, skipped}}
  end

  defp flatten_take(chunks),
    do: chunks |> Enum.reverse() |> Enum.concat() |> Enum.take(@max_matches)

  defp reply_error(msg, frame), do: {:reply, Response.error(Response.tool(), msg), frame}

  defp format_error(:repo_not_found), do: "repo not found (see list_repos)"
  defp format_error(:invalid_ref), do: "invalid ref"
  defp format_error(:git_timeout), do: "grep timed out — narrow the pattern"

  defp format_error(:unresolved_ref),
    do: "repo has no resolvable HEAD (its mirror may need a re-sync)"

  defp format_error({:worker_exit, _reason}), do: "grep failed: a search worker crashed"
  defp format_error({:git, _code, _out}), do: "grep failed — check the pattern is a valid regex"
  defp format_error(reason), do: "grep failed: #{inspect(reason)}"
end
