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
  @lookahead 4 * @max_concurrency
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
  # cap semantics match a sequential walk. Up to @max_concurrency workers run at
  # once, and a new one starts whenever any of them finishes — not only when the
  # oldest does, or one slow repo would idle the other slots. Results that finish
  # ahead of their turn wait in `done`; @lookahead bounds how far ahead of the
  # consumed position work may start, and so how many results can wait.
  #
  # Halts on the first fatal error (so an invalid pattern or a timeout fails fast
  # instead of repeating per repo) and once the aggregate cap is reached; halting
  # kills the in-flight workers, and each worker's git task monitors it (see
  # GitMirror.run_git_task/4) and SIGKILLs git.
  #
  # Workers are `async_nolink` tasks so a crash arrives as a `:DOWN` (reported as
  # an error) instead of taking down the calling MCP session. They are started one
  # by one rather than with `async_stream_nolink`, whose exit when the supervisor
  # is absent arrives over a link and cannot be turned into an error. If the
  # caller itself dies mid-walk the workers run on, bounded by GitMirror's own git
  # timeout. Workers only run git — no DB connections. They run under their own
  # supervisor, not GitMirror's: a worker is the caller that SIGKILLs git when its
  # git task dies, so a restart of either supervisor must leave the other side
  # alive to clean up.
  #
  # Per-repo lists are prepended (O(1)) with a running count and flattened once at
  # the end. `truncated?` is true iff we halted at the cap, or GitMirror.grep/3
  # truncated a repo's own output (conservative on the exactly-cap boundary).
  # With `skip_unresolved?`, a repo whose HEAD does not resolve is reported in
  # `skipped` rather than failing the call.
  defp grep_all(slugs, pattern, skip_unresolved?) do
    state = %{todo: Enum.with_index(slugs), running: %{}, done: %{}, next: 0, pattern: pattern}
    walk(state, {[], 0, false, []}, skip_unresolved?)
  end

  defp walk(state, acc, skip?) do
    state = fill(state)

    case Map.pop(state.done, state.next) do
      {nil, _done} when map_size(state.running) == 0 ->
        {chunks, _count, truncated?, skipped} = acc
        {:ok, flatten_take(chunks), truncated?, Enum.reverse(skipped)}

      {nil, _done} ->
        state |> await_one() |> walk(acc, skip?)

      {result, done} ->
        consume(grep_reduce(result, acc, skip?), %{state | done: done}, skip?)
    end
  end

  defp consume({:cont, acc}, state, skip?),
    do: walk(%{state | next: state.next + 1}, acc, skip?)

  defp consume({:halt, outcome}, state, _skip?) do
    for {_ref, {_index, _slug, task}} <- state.running, do: Task.shutdown(task, :brutal_kill)
    halted(outcome)
  end

  defp halted({:error, reason}), do: {:error, reason}

  defp halted({:capped, chunks, _truncated?, skipped}),
    do: {:ok, flatten_take(chunks), true, Enum.reverse(skipped)}

  defp fill(%{todo: [{slug, index} | todo]} = state)
       when map_size(state.running) < @max_concurrency and index < state.next + @lookahead do
    case start_grep(slug, state.pattern) do
      {:ok, task} ->
        fill(%{
          state
          | todo: todo,
            running: Map.put(state.running, task.ref, {index, slug, task})
        })

      {:error, reason} ->
        result = {:ok, {slug, {:error, reason}}}
        fill(%{state | todo: todo, done: Map.put(state.done, index, result)})
    end
  end

  defp fill(state), do: state

  # The supervisor is absent (mid-restart): async_nolink exits :noproc in this
  # process before any task exists. Same boundary as GitMirror.start_git_task/1.
  defp start_grep(slug, pattern) do
    {:ok, Task.Supervisor.async_nolink(@task_supervisor, fn -> GitMirror.grep(slug, pattern) end)}
  catch
    :exit, {:noproc, _} -> {:error, :git_supervisor_down}
  end

  # Takes the reply (or the crash) of whichever running worker finishes first; the
  # message shapes are the documented `Task.Supervisor.async_nolink/3` contract.
  # No timeout: GitMirror.grep/3 bounds itself.
  defp await_one(%{running: running} = state) do
    receive do
      {ref, result} when is_map_key(running, ref) ->
        Process.demonitor(ref, [:flush])
        finished(state, ref, &{:ok, {&1, result}})

      {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
        finished(state, ref, &{:exit, {&1, reason}})
    end
  end

  defp finished(state, ref, result_for) do
    {{index, slug, _task}, running} = Map.pop(state.running, ref)
    %{state | running: running, done: Map.put(state.done, index, result_for.(slug))}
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
