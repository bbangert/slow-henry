defmodule RetrievalNode.Ingest.Workers.DriveSync do
  @moduledoc """
  Watermark-driven "discover work" job for a Google Drive folder/drive.
  Append-only, same shape as `Ingest.Workers.RepoSync`: fetches Changes since
  the stored `start_page_token`, exports each changed Doc to markdown and
  stages it as a raw `pending_chunks` row, and stages a **deletion entry**
  (`status: "deleted"`, `natural_key: "drive:<doc_id>"`) for each
  removed/unshared doc id — never touches `chunks` directly.
  `Ingest.SourceOwner` is the only process that does (see its moduledoc).

  An exported Doc whose content is binary (`Chunking.binary_content?/1`) also
  stages a deletion entry instead of a content row — `PendingChunks.
  insert_raw_all/1`'s own binary guard would otherwise silently drop it,
  leaving any previously-indexed chunks for that doc stuck in the index
  forever.

  Staging the rows and advancing the cursor happen in ONE `Repo.transaction`
  (a plain write — this job's `unique` window on `source_id` makes it the
  sole writer of its cursor, so no compare-and-set is needed). After commit,
  `Ingest.SourceOwner.notify/1` wakes (or starts) the owner that applies the
  batch.

  `args["rechunk"]` (`Ingest.Rechunk`) first exports every document the source
  already holds again and stages it with `force: true`, one batch per run
  (`Ingest.Rechunk.checkpoint/2`), then syncs as usual — so it can replace a
  waiting plain sync without losing it. A document that fails to export there
  keeps its old chunks and is logged; a batch in which nothing could be
  exported is not moved past, and fails the job (or snoozes it) to be retried.

  A rate limit, on the feed or on an export, returns `{:snooze, seconds}` and
  stops exporting; what was already exported is staged, and not exported again
  when the job resumes (`args["exported"]`). In the usual sync, any
  other export failure stages the successes (idempotent via `chunk_key` on the
  owner's side) but does NOT advance the cursor — advancing past a Doc that
  failed to export would skip it forever, since it won't reappear in a later
  Changes page — and returns `{:error, :export_incomplete}` so Oban retries the
  whole page.

  Lifeline rescues a job after 20 minutes, which would start a second copy, and
  one export may take minutes. So a run stops exporting after `@run_ms` and
  snoozes, resuming like after a rate limit, or after twice that as long as
  nothing came through: a few slow documents mustn't pass for an outage. A sync
  that stops also notes what failed (`args["failed"]`) and tries the rest of the
  page before those again, so they can't hold it back.
  """
  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    unique: [
      # `period: :infinity` with active-only `states` (no :completed) makes an
      # ACTIVE sync the sole one for its source for its whole lifetime — however
      # long it runs — closing the window where a finite period expired while a
      # slow sync was still executing and a second concurrent sync could then
      # regress the cursor / mailbox order. A fresh sync still enqueues once the
      # prior one leaves the active states (completed/discarded/cancelled).
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias RetrievalNode.Chunking
  alias RetrievalNode.Ingest
  alias RetrievalNode.Ingest.{Drive, PendingChunks, Rechunk, SourceOwner}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # Overrun by at most the export under way, so far from Lifeline's rescue.
  @run_ms :timer.minutes(5)
  # Documents a re-chunking job exports per run.
  @rechunk_batch 50

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id} = args} = job) do
    source = Repo.get!(Source, source_id)
    deadline = System.monotonic_time(:millisecond) + run_ms()

    if Source.syncable?(source) do
      if args["rechunk"],
        do: rechunk_and_sync(source, job, deadline),
        else: sync(source, job, deadline)
    else
      Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
      {:cancel, :ineligible}
    end
  end

  defp run_ms, do: Application.get_env(:retrieval_node, :drive, [])[:run_ms] || @run_ms

  defp rechunk_and_sync(source, job, deadline) do
    {outcome, from} = restage(source, Map.get(job.args, "rechunk_from", ""), deadline)
    job = Rechunk.checkpoint(job, from)

    cond do
      outcome != :ok -> outcome
      from -> {:snooze, 1}
      true -> sync(source, job, deadline)
    end
  end

  # Stages one batch of the documents from `from` on. Returns the outcome and
  # the first document a later run still has to export, nil when none is left.
  defp restage(source, from, deadline) do
    docs = Ingest.drive_docs(source.id, from, @rechunk_batch + 1)
    {exports, stopped} = export_all(source, Enum.take(docs, @rechunk_batch), deadline)
    rows = for {:ok, row} <- exports, do: Map.put(row, :force, true)

    {:ok, _ids} = PendingChunks.insert_raw_all(rows)
    SourceOwner.notify(source.id)

    failures = export_failures(exports)

    unconfigured = Enum.find_value(failures, &unconfigured_vars/1)

    cond do
      unconfigured ->
        {not_configured(source, unconfigured), from}

      # Nothing came through: an outage, not one bad document. Stay here.
      failures != [] and rows == [] ->
        {rate_limit(stopped) || {:error, :export_incomplete}, from}

      true ->
        Enum.each(failures, &log_skipped(source, &1))
        # The first document not tried: the one it stopped at, or the next batch's.
        {rate_limit(stopped) || :ok,
         docs |> Enum.drop(length(exports)) |> Enum.find_value(& &1.doc_id)}
    end
  end

  # A document gone since it was indexed is the Changes feed's to remove.
  defp export_failures(exports) do
    for {:error, {_id, reason} = failure} <- exports,
        not match?({:drive_http, 404, _}, reason),
        do: failure
  end

  defp unconfigured_vars({_doc_id, {:not_configured, vars}}), do: vars
  defp unconfigured_vars(_failure), do: nil

  defp log_skipped(source, {doc_id, reason}) do
    Logger.warning(
      "source=#{source.name} rechunk: doc=#{doc_id} keeps its old chunks, " <>
        "export failed: #{inspect(reason)}"
    )
  end

  # Exports in order up to the first rate limit, or until time is up:
  # {results, nil | {:snooze, seconds} | :timeout}. Always tries one, and has
  # twice the time while nothing came through.
  defp export_all(source, docs, deadline) do
    {results, stopped} =
      Enum.reduce_while(docs, {[], nil}, fn doc, {results, nil} ->
        case out_of_time?(results, deadline) || raw_row(source, doc) do
          true -> {:halt, {results, :timeout}}
          {:snooze, _} = snooze -> {:halt, {results, snooze}}
          result -> {:cont, {[result | results], nil}}
        end
      end)

    {Enum.reverse(results), stopped}
  end

  defp out_of_time?([], _deadline), do: false

  defp out_of_time?(results, deadline) do
    extra = if Enum.any?(results, &match?({:ok, _}, &1)), do: 0, else: run_ms()
    System.monotonic_time(:millisecond) >= deadline + extra
  end

  defp rate_limit({:snooze, _seconds} = snooze), do: snooze
  defp rate_limit(_nil_or_timeout), do: nil

  defp sync(%Source{id: source_id} = source, job, deadline) do
    state = get_or_create_sync_state(source_id)
    cursor = Map.get(state.cursor || %{}, "start_page_token")

    case Drive.fetch_changes(cursor) do
      {:ok, changes} -> ingest(source, job, state, changes, deadline)
      {:snooze, seconds} -> {:snooze, seconds}
      {:error, {:not_configured, vars}} -> not_configured(source, vars)
      {:error, reason} -> {:error, reason}
    end
  end

  defp ingest(source, job, state, changes, deadline) do
    %{changed: changed, removed: removed, cursor: new_cursor} = changes
    deletion_rows = Enum.map(removed, &deletion_row(source, &1))
    exported = Map.get(job.args, "exported", %{})
    failed = Map.get(job.args, "failed", %{})
    # By change time too: a Doc edited again since has to be exported again.
    done? = &(&1.time && &1.time in [exported[&1.doc_id], failed[&1.doc_id]])
    {passed, changed} = Enum.split_with(changed, done?)
    failed_before? = Enum.any?(passed, &(failed[&1.doc_id] == &1.time))
    {results, stopped} = export_all(source, changed, deadline)
    content_rows = for {:ok, row} <- results, do: row

    failed? = failed_before? or Enum.any?(results, &match?({:error, _}, &1))
    outcome = page_outcome(stopped, failed?)

    stage_and_maybe_advance(source, state, new_cursor, deletion_rows ++ content_rows, outcome)

    if stopped || failed_before? do
      {ok, errors} = changed |> Enum.zip(results) |> Enum.split_with(&match?({_, {:ok, _}}, &1))
      # Once all of the page was tried, the retry tries the failed ones again.
      failed = if stopped, do: note(failed, errors), else: %{}
      args = Map.merge(job.args, %{"exported" => note(exported, ok), "failed" => failed})
      {:ok, _job} = Oban.update_job(job, %{args: args})
    end

    outcome
  end

  defp page_outcome({:snooze, _seconds} = snooze, _failed?), do: snooze
  defp page_outcome(:timeout, _failed?), do: {:snooze, 1}
  defp page_outcome(nil, true), do: {:error, :export_incomplete}
  defp page_outcome(nil, false), do: :ok

  defp note(noted, results),
    do: for({doc, _result} <- results, into: noted, do: {doc.doc_id, doc.time})

  defp deletion_row(source, doc_id) do
    %{
      source: "drive",
      source_id: source.id,
      source_type: "drive_folder",
      natural_key: "drive:#{doc_id}",
      metadata: %{"doc_id" => doc_id},
      status: "deleted"
    }
  end

  defp raw_row(source, doc) do
    case Drive.export_doc(doc.doc_id) do
      {:ok, text} ->
        if Chunking.binary_content?(text) do
          # Present but unstageable as text — reconcile away whatever chunks
          # this doc had under its previous (text) content instead of
          # letting insert_raw_all/1's own guard silently drop the row.
          {:ok, deletion_row(source, doc.doc_id)}
        else
          {:ok,
           %{
             source: "drive",
             source_id: source.id,
             source_type: "drive_folder",
             lang: "markdown",
             natural_key: "drive:#{doc.doc_id}",
             content_hash: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower),
             raw_content: text,
             metadata: %{"doc_id" => doc.doc_id, "name" => doc.name}
           }}
        end

      {:snooze, seconds} ->
        {:snooze, seconds}

      {:error, reason} ->
        {:error, {doc.doc_id, reason}}
    end
  end

  # Advancing the cursor past a Doc we didn't export would skip it forever (it
  # won't reappear in the next Changes page), so unless `outcome` is :ok the
  # successes are still staged (idempotent via chunk_key on the owner's side)
  # but the cursor is left put, for Oban to re-run the page. Either way,
  # whatever WAS staged is committed and notified — a partial page isn't held
  # back waiting for the whole page to succeed.
  defp stage_and_maybe_advance(source, state, new_cursor, rows, outcome) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          if rows != [], do: {:ok, _ids} = PendingChunks.insert_raw_all(rows)

          if outcome == :ok, do: advance_watermark!(state, new_cursor)

          :ok
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
  end

  defp advance_watermark!(_state, nil), do: :ok

  defp advance_watermark!(state, cursor) do
    state
    |> SyncState.changeset(%{
      cursor: Map.put(state.cursor || %{}, "start_page_token", cursor),
      status: :idle,
      last_synced_at: DateTime.utc_now()
    })
    |> Repo.update!()
  end

  # Retrying can't help until the server restarts with credentials. Cancelling
  # records the reason on the job and leaves `last_synced_at` alone; the next
  # cron tick tries again.
  defp not_configured(source, vars) do
    Logger.warning(
      "source=#{source.name} not synced: credentials missing, set #{Enum.join(vars, ", ")} (or DRIVE_ACCESS_TOKEN)"
    )

    {:cancel, {:not_configured, vars}}
  end

  defp get_or_create_sync_state(source_id) do
    case Repo.get_by(SyncState, source_id: source_id) do
      nil -> Repo.insert!(%SyncState{source_id: source_id, cursor: %{}, status: :idle})
      state -> state
    end
  end
end
