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
  @task_supervisor RetrievalNode.GrepTaskSupervisor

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
  # cap semantics match a sequential walk: a window of at most @max_concurrency
  # tasks, refilled as its head is consumed. Halts on the first fatal error (so an
  # invalid pattern or a timeout fails fast instead of repeating per repo) and once
  # the aggregate cap is reached; halting kills the in-flight workers, and each
  # worker's git task monitors it (see GitMirror.run_git_task/4) and SIGKILLs git.
  #
  # Workers are `async_nolink` tasks so a crash arrives as an `{:exit, _}` result
  # (reported as an error) instead of taking down the calling MCP session. They are
  # started one by one rather than with `async_stream_nolink`, whose exit when the
  # supervisor is absent arrives over a link and cannot be turned into an error.
  # If the caller itself dies mid-walk the workers run on, bounded by GitMirror's
  # own git timeout. Workers only run git — no DB connections. They run under
  # their own supervisor, not GitMirror's: a worker is the caller that SIGKILLs
  # git when its git task dies, so a restart of either supervisor must leave the
  # other side alive to clean up.
  #
  # Per-repo lists are prepended (O(1)) with a running count and flattened once at
  # the end. `truncated?` is true iff we halted at the cap, or GitMirror.grep/3
  # truncated a repo's own output (conservative on the exactly-cap boundary).
  # With `skip_unresolved?`, a repo whose HEAD does not resolve is reported in
  # `skipped` rather than failing the call.
  defp grep_all(slugs, pattern, skip_unresolved?) do
    {first, rest} = Enum.split(slugs, @max_concurrency)
    window = Enum.map(first, &start_grep(&1, pattern))
    walk(window, rest, pattern, {[], 0, false, []}, skip_unresolved?)
  end

  defp walk([], [], _pattern, {chunks, _count, truncated?, skipped}, _skip?),
    do: {:ok, flatten_take(chunks), truncated?, Enum.reverse(skipped)}

  defp walk([head | window], rest, pattern, acc, skip?) do
    case grep_reduce(await_grep(head), acc, skip?) do
      {:cont, acc} ->
        {next, rest} = Enum.split(rest, 1)
        walk(window ++ Enum.map(next, &start_grep(&1, pattern)), rest, pattern, acc, skip?)

      {:halt, outcome} ->
        for {_slug, {:ok, task}} <- window, do: Task.shutdown(task, :brutal_kill)
        halted(outcome)
    end
  end

  defp halted({:error, reason}), do: {:error, reason}

  defp halted({:capped, chunks, _truncated?, skipped}),
    do: {:ok, flatten_take(chunks), true, Enum.reverse(skipped)}

  # The supervisor is absent (mid-restart): async_nolink exits :noproc in this
  # process before any task exists. Same boundary as GitMirror.start_git_task/1.
  defp start_grep(slug, pattern) do
    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn -> GitMirror.grep(slug, pattern) end)

    {slug, {:ok, task}}
  catch
    :exit, {:noproc, _} -> {slug, {:error, :git_supervisor_down}}
  end

  # No timeout here: GitMirror.grep/3 bounds itself.
  defp await_grep({slug, {:error, reason}}), do: {:ok, {slug, {:error, reason}}}

  defp await_grep({slug, {:ok, task}}) do
    case Task.yield(task, :infinity) do
      {:ok, result} -> {:ok, {slug, result}}
      {:exit, reason} -> {:exit, {slug, reason}}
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

  defp format_error(:git_supervisor_down), do: "grep is temporarily unavailable — retry"
  defp format_error({:worker_exit, _reason}), do: "grep failed: a search worker crashed"
  defp format_error({:git, _code, _out}), do: "grep failed — check the pattern is a valid regex"
  defp format_error(reason), do: "grep failed: #{inspect(reason)}"
end
