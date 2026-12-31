defmodule RetrievalNode.Ingest.SourceOwner do
  @moduledoc """
  The ingest pipeline's Boundary layer (per *Designing Elixir Systems with
  OTP*'s Data/Functions/Boundary split): one `GenServer` per source, the ONLY
  process that writes `chunks`/graph rows for that source. Its mailbox is the
  serialization point — not a DB lock, generation counter, or tombstone —
  because a single BEAM node is the deployment premise (see the plan). Two
  concurrent `notify/1` calls for the same source coalesce onto the same
  process; two rows for the same file can never race each other into
  `Ingest.FileIngest.apply/2` because this process only ever runs one at a
  time.

  ## The mailbox: `pending_chunks` IS the durable queue

  Discovery workers (`RepoSync`/`DriveSync`/`JiraSync`) only ever append rows
  — content rows and deletion entries — then call `notify/1`. They never touch
  `chunks`. The raw rows themselves are this source's per-file FIFO: the
  `pending_chunks` bigserial `id` is arrival order, which is version order,
  which is the order `Ingest.FileIngest.apply/2` is called in (after
  collapsing to the newest row per file — see `pass/1` below). Nothing about
  ordering lives in this process's memory; it lives in the table.

  A `"reembed"` row (`Embedding.Reembed`) is handled here too, so re-embedding
  stored chunks has the same single writer as ingest. It stays in the mailbox
  until its last batch, and each pass does one batch of it, so files that
  arrive meanwhile are applied between batches.

  ## Lifecycle

  Started on demand (`notify/1`/`drain/1`/`gc/1` all start-if-absent) under
  `Ingest.SourceSupervisor`, registered via `Ingest.SourceRegistry` so at most
  one owner ever exists per `source_id` at a time (`Registry, keys: :unique`
  is the actual uniqueness guarantee — nothing else enforces it). It stops
  itself after `@idle_ms` of inactivity (90 active sources should not mean 90
  live processes between syncs), except while a `"reembed"` row is backing off
  after a failure: an inactive or denied source has no sync to start an owner
  for it again. `:transient` restart means that normal stop
  is left alone, but a crash (a poison file this process's own `try/rescue`
  didn't contain, a NIF-level fault) is restarted by `SourceSupervisor`.

  A fresh owner (first start, OR a restart after a crash) does exactly the
  same thing either way: read `pending_chunks` for this source and drain it.
  Nothing is lost (the table survives the process) and nothing is duplicated
  (`Ingest.FileIngest.apply/2` is idempotent per `chunk_key`, and only deletes
  its raw row on success — a crash mid-apply leaves the row for the restarted
  owner to pick up and re-apply from scratch).

  ## Embedding outages

  `Embedding.Unavailable` means the embedding backend is down, not that the
  file is bad, so it never spends a row's attempt: `apply_row/4` gives the
  attempt back (`PendingChunks.release_attempt/1`), the pass stops (the rest of
  the page would only parse and chunk files to fail at embed), and the owner
  PAUSES itself. A paused owner stays alive (rows are waiting on it, so it does
  not idle-stop) and retries with one timer whose delay doubles from
  `@retry_base_ms` to `@retry_max_ms`; any pass that finishes without
  `Unavailable` resets it. `notify/1` and queued self-drains are ignored while paused (the timer already
  covers the new rows); `drain/1` still runs a pass, and returns instead of looping while paused,
  with `unavailable: true` in its stats.

  ## Graph orphan reaping

  `Graph.gc_orphaned_entities/2` deletes zero-mention entities and must never
  interleave with a write that is about to attach mentions, so it only ever
  runs inside this process. Two entry points, both serialized with passes by
  the mailbox: `gc/1` (a synchronous call, for sweeps and ops) and an
  automatic reap at the end of any pass that reconciled chunks away or applied
  a deletion/unindexable entry — the paths that strand entities in bulk. A
  pass that only added or updated chunks does not reap, to keep the per-pass
  cost off the common path: an update can still orphan an entity (a chunk
  that stops calling `helper` drops `helper`'s last mention while keeping its
  `chunk_key`), and those are left for the periodic per-source sweep through
  `gc/1`.
  """

  use GenServer

  require Logger

  alias RetrievalNode.Embedding.{Reembed, Unavailable}
  alias RetrievalNode.Graph
  alias RetrievalNode.Ingest.{FileIngest, PendingChunks}

  @max_file_attempts 5
  @rows_per_pass 50
  @idle_ms 60_000
  # Paused-owner retry backoff; both overridable via
  # `config :retrieval_node, :source_owner_retry_base_ms` / `:source_owner_retry_max_ms`.
  @retry_base_ms 15_000
  @retry_max_ms 300_000

  @type source_id :: binary()

  # --- API -------------------------------------------------------------

  @doc false
  def child_spec(source_id) do
    %{
      id: {__MODULE__, source_id},
      start: {__MODULE__, :start_link, [source_id]},
      restart: :transient
    }
  end

  @doc false
  def start_link(source_id) do
    GenServer.start_link(__MODULE__, source_id, name: via(source_id))
  end

  @doc """
  Max attempts before a row is left marked instead of retried. Public (not a
  private module attribute duplicated in two places) because `PendingChunks`'
  `drainable/2` and `failed_count/0` both need the exact same ceiling.
  """
  @spec max_file_attempts() :: pos_integer()
  def max_file_attempts, do: @max_file_attempts

  @doc """
  Fire-and-forget "you have mail" for `source_id`: starts its owner if one
  isn't running, else wakes the running one with a non-blocking cast — either way,
  `init`'s (or the running owner's) drain picks up whatever is now in the
  table. `:ok` in every case; this is a hint, not a guarantee the drain
  has happened by the time it returns (`drain/1` is the synchronous version).

  Two gates make this a no-op in situations where starting an owner would be
  wrong:

    * `Application.get_env(:retrieval_node, :source_owner_notify, true)` false
      (the test env) — discovery-worker tests must not spawn owner processes
      that then race the DataCase sandbox; owner tests start owners
      explicitly.
    * `Ingest.SourceSupervisor` not registered at all — this VM isn't running
      the ingest supervision tree in the way that starting owners here would
      be safe (see `Ingest.Supervisor`'s moduledoc: an admin task, or the
      hot-reloaded dev node between an old and new `Ingest.Supervisor`).
      Logs a warning and returns `:ok` — rows are durable, so whichever VM
      does own ingest picks this source up on its own next boot/notify.
  """
  @spec notify(source_id()) :: :ok
  def notify(source_id) do
    cond do
      not owner_starts_enabled?() ->
        :ok

      is_nil(Process.whereis(RetrievalNode.Ingest.SourceSupervisor)) ->
        Logger.warning(
          "Ingest.SourceOwner.notify/1: SourceSupervisor not running in this VM " <>
            "(dev node mid-restart) — rows are durable, source_id=#{source_id}"
        )

        :ok

      true ->
        start_or_notify(source_id)
    end
  end

  # Whether THIS VM may start owners in response to a notify. In production
  # (`:source_owner_notify` unset) this is gated on the VM actually running
  # ingest queues — `Application` starts `Ingest.Supervisor` (and thus
  # `SourceSupervisor`) on every VM, so the supervisor being up is NOT proof
  # this VM runs ingest; a `queues: []` admin/`iex` VM must never start an
  # owner and become a second writer. Tests set `:source_owner_notify`
  # explicitly (false to suppress owner spawns in discovery-worker tests, true
  # to exercise the real notify path) — an explicit value overrides the
  # queue check, since the test Oban runs in `testing: :manual`.
  defp owner_starts_enabled? do
    case Application.get_env(:retrieval_node, :source_owner_notify) do
      nil -> RetrievalNode.Ingest.Supervisor.running_ingest_queues?()
      override -> override
    end
  end

  # Fire-and-forget by design: `start_child` drains a fresh owner via
  # `handle_continue`; an already-running owner is woken with a non-blocking
  # `cast` so the discovery job caller never blocks on (or times out against)
  # an owner that's mid-pass. The one race a `call`+retry would have caught —
  # the owner idle-stopping between this lookup and the cast — is benign here:
  # the rows are already durably committed, so the source's next discovery
  # tick (or the boot-resume Task) notifies again and picks them up. A cast to
  # a just-dead pid is simply dropped.
  defp start_or_notify(source_id) do
    case DynamicSupervisor.start_child(
           RetrievalNode.Ingest.SourceSupervisor,
           child_spec(source_id)
         ) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, pid}} ->
        GenServer.cast(pid, :notify)

      {:error, reason} ->
        Logger.warning(
          "Ingest.SourceOwner.notify/1: start_child failed source_id=#{source_id} " <>
            "reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  @doc """
  Synchronous drain: ensure `source_id`'s owner is started, then run passes
  until nothing is drainable, or until a pass hits `Embedding.Unavailable`
  (the owner then pauses and retries on its own; see "Embedding outages"). For tests and ops — bypasses the
  `:source_owner_notify` gate entirely (a caller asking to drain wants it to
  actually happen).

  Returns **cumulative** stats — every pass this owner has run since it
  started, not just the passes this call's own loop drove. A fresh owner's
  `init/1` runs its first pass via `handle_continue` before handling ANY
  queued message (OTP's own guarantee), so a `drain/1` call racing right
  after start would otherwise see only its own (often zero-row) loop and
  undercount — or on an already-drained queue, report zero applied even
  though the continue-triggered pass already did the work. Accumulating in
  the owner's state across every pass (`handle_continue`, `handle_info(:drain)`,
  and this call's own loop alike) makes the count immune to that ordering.

  The stats map additionally carries `unavailable: boolean()` — true when the
  owner is paused on an embedding outage, so rows may remain.
  """
  @spec drain(source_id()) :: {:ok, map()}
  def drain(source_id) do
    pid = ensure_started(source_id)
    GenServer.call(pid, :drain, :infinity)
  end

  @doc """
  Like `drain/1`, but does not return while the owner is paused on an embedding
  outage: the call is held until the owner has recovered and drained, so the
  reply always has `unavailable: false`. The owner's own retry timer drives the
  recovery; the caller only waits.

  For `Ingest.ResumeCoordinator`, whose concurrency slot must stay occupied by
  a source for as long as that source's owner still has work to do.
  """
  @spec await_drained(source_id()) :: {:ok, map()}
  def await_drained(source_id) do
    pid = ensure_started(source_id)
    GenServer.call(pid, :await_drained, :infinity)
  end

  @doc """
  Synchronous per-source GC: ensure `source_id`'s owner is started, then reap
  that source's zero-mention entities inside the owner (see "Graph orphan
  reaping" in the moduledoc). Returns the number of entities deleted.
  """
  @spec gc(source_id()) :: {:ok, non_neg_integer()}
  def gc(source_id) do
    pid = ensure_started(source_id)
    GenServer.call(pid, :gc, :infinity)
  end

  defp ensure_started(source_id) do
    case DynamicSupervisor.start_child(
           RetrievalNode.Ingest.SourceSupervisor,
           child_spec(source_id)
         ) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc "Stop `source_id`'s owner if one is registered (a no-op otherwise). Tests use this in `on_exit`."
  @spec stop(source_id()) :: :ok
  def stop(source_id) do
    case whereis(source_id) do
      nil -> :ok
      pid -> GenServer.stop(pid, :normal)
    end
  end

  @doc "The registered pid for `source_id`'s owner, or `nil` if none is running."
  @spec whereis(source_id()) :: pid() | nil
  def whereis(source_id), do: GenServer.whereis(via(source_id))

  defp via(source_id), do: {:via, Registry, {RetrievalNode.Ingest.SourceRegistry, source_id}}

  # --- callbacks ---------------------------------------------------------

  @impl GenServer
  def init(source_id) do
    state = %{
      source_id: source_id,
      stats: empty_stats(),
      retry_timer: nil,
      backoff_ms: nil,
      waiters: []
    }

    {:ok, state, {:continue, :drain}}
  end

  @impl GenServer
  def handle_continue(:drain, state), do: run_one_pass(state)

  @impl GenServer
  def handle_info(:drain, state) do
    # A self-sent continuation queued by a full page can still be in the
    # mailbox after a `drain/1` call has ended paused. While paused, passes run
    # only on the retry timer or an explicit drain call, so drop it; the retry
    # picks the remaining rows up.
    if paused?(state),
      do: {:noreply, state, idle_timeout(state)},
      else: run_one_pass(state)
  end

  # The paused owner's retry. The timer's own ref is in the message, so a
  # retry that fired just before `cancel_retry/1` and is still in the mailbox
  # is recognised as stale and dropped instead of running an unscheduled pass.
  @impl GenServer
  def handle_info({:timeout, ref, :retry}, %{retry_timer: ref} = state),
    do: run_one_pass(%{state | retry_timer: nil})

  def handle_info({:timeout, _stale, :retry}, state),
    do: {:noreply, state, idle_timeout(state)}

  @impl GenServer
  def handle_info(:timeout, state) do
    cond do
      paused?(state) -> {:noreply, state}
      PendingChunks.drainable?(state.source_id) -> {:noreply, state, {:continue, :drain}}
      # Backing off: stay, and look again after another idle period.
      PendingChunks.reembed_pending?(state.source_id) -> {:noreply, state, @idle_ms}
      true -> {:stop, :normal, state}
    end
  end

  @impl GenServer
  def handle_cast(:notify, state) do
    # A paused owner already knows it has mail and has a retry scheduled. A
    # pass now would only parse a file to fail at embed again, and a burst of
    # notifies would run the backoff up to its cap.
    if paused?(state),
      do: {:noreply, state},
      else: {:noreply, state, {:continue, :drain}}
  end

  @impl GenServer
  def handle_call(:drain, _from, state) do
    state = state |> drain_loop() |> release_waiters()
    {:reply, drain_reply(state), state, idle_timeout(state)}
  end

  # Like :drain, but a caller that finds the owner paused is parked and
  # answered by the pass that finally drains the source (see release_waiters/1).
  @impl GenServer
  def handle_call(:await_drained, from, state) do
    state = drain_loop(state)

    if paused?(state) do
      {:noreply, %{state | waiters: [from | state.waiters]}, idle_timeout(state)}
    else
      state = release_waiters(state)
      {:reply, drain_reply(state), state, idle_timeout(state)}
    end
  end

  @impl GenServer
  def handle_call(:gc, _from, state) do
    deleted = Graph.gc_orphaned_entities(state.source_id)
    {:reply, {:ok, deleted}, state, idle_timeout(state)}
  end

  # A pass that left something drainable means more is waiting right behind it
  # — send ourselves another :drain rather than
  # looping inline, so a :notify/:drain call arriving mid-drain still gets to
  # interleave (the mailbox stays responsive between passes). Every pass's
  # stats are merged into the owner's cumulative state.stats (see drain/1's
  # @doc) regardless of which code path ran it.
  defp run_one_pass(state) do
    case settled_pass(state) do
      {state, :more} ->
        send(self(), :drain)
        {:noreply, state}

      {state, :done} ->
        state = release_waiters(state)
        {:noreply, state, idle_timeout(state)}

      {state, {:unavailable, _}} ->
        {:noreply, state, idle_timeout(state)}
    end
  end

  # Loops while a pass reports more work; stops once nothing is drainable, and
  # immediately on an outage (looping would spin). `paused?/1` on the returned
  # state says which.
  defp drain_loop(state) do
    case settled_pass(state) do
      {state, {:unavailable, _}} ->
        state

      {state, status} ->
        if status == :more or PendingChunks.drainable?(state.source_id),
          do: drain_loop(state),
          else: state
    end
  end

  # The one way a pass is run: cancel the outstanding retry, run the pass, fold
  # its stats and its outcome into the state. Every pass is settled on its own,
  # so the backoff always reflects the latest pass whichever path drove it.
  defp settled_pass(state) do
    state = cancel_retry(state)
    {stats, status} = pass(state.source_id)
    {settle(%{state | stats: merge_stats(state.stats, stats)}, status), status}
  end

  defp drain_reply(state), do: {:ok, Map.put(state.stats, :unavailable, paused?(state))}

  # Answer every parked `await_drained/1` caller — but never while paused: a
  # waiter is promised a drained source, and the resume coordinator frees its
  # concurrency slot on the reply. The check lives here, not at the call
  # sites, so no path (a `drain/1` from ops during the outage included) can
  # release a waiter early.
  defp release_waiters(%{waiters: []} = state), do: state

  defp release_waiters(state) do
    if paused?(state) do
      state
    else
      Enum.each(state.waiters, &GenServer.reply(&1, drain_reply(state)))
      %{state | waiters: []}
    end
  end

  # --- pause/recover state ----------------------------------------------------

  defp paused?(state), do: state.backoff_ms != nil

  # A paused owner must not idle-stop: rows are waiting on it.
  defp idle_timeout(state), do: if(paused?(state), do: :infinity, else: @idle_ms)

  defp cancel_retry(%{retry_timer: nil} = state), do: state

  defp cancel_retry(%{retry_timer: ref} = state) do
    :erlang.cancel_timer(ref)
    %{state | retry_timer: nil}
  end

  # Fold a pass outcome into the owner's pause state. Exactly one retry timer
  # is ever outstanding: it is cancelled before every pass and replaced here.
  defp settle(state, {:unavailable, error}) do
    backoff = next_backoff(state.backoff_ms)

    message =
      "Ingest.SourceOwner embedding backend unavailable source_id=#{state.source_id} " <>
        "retry_in_ms=#{backoff}: #{Exception.message(error)}"

    if paused?(state), do: Logger.debug(message), else: Logger.warning(message)

    state = cancel_retry(state)
    ref = :erlang.start_timer(backoff, self(), :retry)
    %{state | backoff_ms: backoff, retry_timer: ref}
  end

  defp settle(state, status) when status in [:more, :done] do
    if paused?(state) do
      Logger.info("Ingest.SourceOwner embedding backend recovered source_id=#{state.source_id}")
    end

    %{cancel_retry(state) | backoff_ms: nil}
  end

  defp next_backoff(nil), do: retry_base_ms()
  defp next_backoff(prev), do: min(prev * 2, retry_max_ms())

  defp retry_base_ms,
    do: Application.get_env(:retrieval_node, :source_owner_retry_base_ms, @retry_base_ms)

  defp retry_max_ms,
    do: Application.get_env(:retrieval_node, :source_owner_retry_max_ms, @retry_max_ms)

  defp empty_stats,
    do: %{applied: 0, skipped: 0, failed: 0, superseded: 0, embedded: 0, reused: 0}

  defp merge_stats(a, b), do: Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)

  # --- one pass ------------------------------------------------------------

  # Returns `{stats, :more | :done | {:unavailable, exception}}`. An outage
  # halts the page at the failing row; rows applied before it still count and
  # are reaped.
  defp pass(source_id) do
    # Reduce the WHOLE source to one row per file (newest per identity, force
    # carried forward) durably in SQL BEFORE taking a page, so "newest per file"
    # holds across the whole mailbox, not just this 50-row page, and a merged
    # force survives a crash (see PendingChunks.collapse_source/1).
    superseded = PendingChunks.collapse_source(source_id)

    rows = PendingChunks.drainable(source_id, limit: @rows_per_pass)

    {stats, reap?, outage} =
      Enum.reduce_while(rows, {%{empty_stats() | superseded: superseded}, false, nil}, fn row,
                                                                                          {stats,
                                                                                           reap?,
                                                                                           _} ->
        case apply_row(source_id, row, stats, reap?) do
          {:unavailable, error} -> {:halt, {stats, reap?, error}}
          {stats, reap?} -> {:cont, {stats, reap?, nil}}
        end
      end)

    gcd = if reap?, do: Graph.gc_orphaned_entities(source_id), else: 0

    # A pass that touched no rows (a `notify/1` on a source with nothing new —
    # e.g. a routine sync tick that staged nothing) is logged at debug, not
    # info, so idle notifies don't flood production logs.
    log_pass(source_id, stats, rows, gcd)

    status =
      cond do
        outage != nil -> {:unavailable, outage}
        # A full page, or a reembed row with batches left.
        length(rows) == @rows_per_pass or PendingChunks.drainable?(source_id) -> :more
        true -> :done
      end

    {stats, status}
  end

  defp log_pass(source_id, stats, drained, gcd) do
    message =
      "Ingest.SourceOwner pass source_id=#{source_id} applied=#{stats.applied} " <>
        "skipped=#{stats.skipped} failed=#{stats.failed} superseded=#{stats.superseded} " <>
        "embedded=#{stats.embedded} reused=#{stats.reused} gcd=#{gcd}"

    if drained == [] and stats.superseded == 0,
      do: Logger.debug(message),
      else: Logger.info(message)
  end

  defp apply_row(source_id, row, stats, reap?) do
    force? = row.force
    row = PendingChunks.mark_attempt(row)
    on_parse_crash = if row.attempts >= @max_file_attempts, do: :heuristic, else: :error

    result =
      try do
        apply_entry(row, force: force?, on_parse_crash: on_parse_crash)
      rescue
        error in Unavailable -> {:unavailable, error}
        error -> {:error, {error, __STACKTRACE__}}
      catch
        # Both non-exception non-local exits reach the normal failure path, so a
        # throwing chunk/embed impl marks the row (and, at the ceiling, redacts
        # raw_content) instead of crashing the owner and stranding the payload.
        :throw, value -> {:error, {:throw, value}}
        :exit, reason -> {:error, {:exit, reason}}
      end

    case result do
      {:unavailable, error} ->
        # Not the file's fault: give the attempt back so the row stays drainable.
        PendingChunks.release_attempt(row)
        {:unavailable, error}

      {:ok, summary} ->
        # `embedded`/`reused` only exist on an :indexed summary; deletions and
        # unindexable files embed nothing.
        stats = %{
          stats
          | applied: stats.applied + 1,
            embedded: stats.embedded + Map.get(summary, :embedded, 0),
            reused: stats.reused + Map.get(summary, :reused, 0)
        }

        {stats, reap? or reap_for?(summary)}

      {:skipped, :unchanged} ->
        {%{stats | skipped: stats.skipped + 1}, reap?}

      {:error, reason} ->
        handle_failure(source_id, row, reason)
        {%{stats | failed: stats.failed + 1}, reap?}
    end
  end

  defp apply_entry(%{status: "reembed"} = row, _opts), do: Reembed.apply(row)
  defp apply_entry(row, opts), do: FileIngest.apply(row, opts)

  # Chunk removal strands entities in bulk, so it triggers a reap. An in-place
  # update can orphan one too (a dropped call target); the periodic sweep via
  # gc/1 catches those, keeping the reap off the common path.
  defp reap_for?(%{reconciled: n}) when n > 0, do: true
  defp reap_for?(%{action: action}) when action in [:deleted, :unindexable], do: true
  defp reap_for?(_summary), do: false

  defp handle_failure(source_id, row, reason) do
    minutes = min(Integer.pow(2, row.attempts), 30)
    retry_after = DateTime.add(DateTime.utc_now(), minutes * 60, :second)
    PendingChunks.mark_failure(row, reason, retry_after)

    message =
      "Ingest.SourceOwner: apply failed source_id=#{source_id} pending_chunk_id=#{row.id} " <>
        "attempts=#{row.attempts} reason=#{inspect(reason)}"

    if row.attempts >= @max_file_attempts do
      Logger.error(message <> " — giving up after #{row.attempts} attempts")
    else
      Logger.warning(message)
    end
  end
end
