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
  already holds again and stages it with `force: true`, then syncs as usual —
  so it can replace a waiting plain sync without losing it.

  A 429 returns `{:snooze, seconds}`. An export failure stages the
  successes (idempotent via `chunk_key` on the owner's side) but does NOT
  advance the cursor — advancing past a Doc that failed to export would skip
  it forever, since it won't reappear in a later Changes page — and returns
  `{:error, :export_incomplete}` so Oban retries the whole page.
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
  alias RetrievalNode.Ingest.{Drive, PendingChunks, SourceOwner}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # Staged and handed to the owner this many at a time, so a large folder is
  # applied while it is still being exported.
  @rechunk_batch 50

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id} = args}) do
    source = Repo.get!(Source, source_id)

    if Source.syncable?(source) do
      if args["rechunk"], do: rechunk_and_sync(source), else: sync(source)
    else
      Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
      {:cancel, :ineligible}
    end
  end

  # A failed export doesn't hold the sync back; it fails the job, to be retried.
  defp rechunk_and_sync(source) do
    restaged = restage(source)

    with :ok <- sync(source), do: restaged
  end

  defp restage(source) do
    source.id
    |> Ingest.drive_docs()
    |> Enum.chunk_every(@rechunk_batch)
    |> Enum.reduce(:ok, fn docs, result ->
      exports = Enum.map(docs, &raw_row(source, &1))
      rows = for {:ok, row} <- exports, do: Map.put(row, :force, true)

      {:ok, _ids} = PendingChunks.insert_raw_all(rows)
      SourceOwner.notify(source.id)

      if Enum.any?(exports, &export_failed?/1), do: {:error, :export_incomplete}, else: result
    end)
  end

  # A document gone since it was indexed is the Changes feed's to remove.
  defp export_failed?({:error, {_doc_id, {:drive_http, 404, _}}}), do: false
  defp export_failed?({:error, _}), do: true
  defp export_failed?({:ok, _}), do: false

  defp sync(%Source{id: source_id} = source) do
    state = get_or_create_sync_state(source_id)
    cursor = Map.get(state.cursor || %{}, "start_page_token")

    case Drive.fetch_changes(cursor) do
      {:ok, changes} -> ingest(source, state, changes)
      {:snooze, seconds} -> {:snooze, seconds}
      {:error, {:not_configured, vars}} -> not_configured(source, vars)
      {:error, reason} -> {:error, reason}
    end
  end

  defp ingest(source, state, %{changed: changed, removed: removed, cursor: new_cursor}) do
    deletion_rows = Enum.map(removed, &deletion_row(source, &1))
    results = Enum.map(changed, &raw_row(source, &1))
    content_rows = for {:ok, row} <- results, do: row

    stage_and_maybe_advance(source, state, new_cursor, deletion_rows ++ content_rows, results)
  end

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

      {:error, reason} ->
        {:error, {doc.doc_id, reason}}
    end
  end

  # Advancing the cursor past a Doc we failed to export would skip it forever
  # (it won't reappear in the next Changes page), so the successes are still
  # staged (idempotent via chunk_key on the owner's side) but the cursor is
  # left put and {:error, :export_incomplete} is returned so Oban re-runs the
  # page. Either way, whatever WAS staged is committed and notified — a
  # partial page isn't held back waiting for the whole page to succeed.
  defp stage_and_maybe_advance(source, state, new_cursor, rows, export_results) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          if rows != [], do: {:ok, _ids} = PendingChunks.insert_raw_all(rows)

          if not Enum.any?(export_results, &match?({:error, _}, &1)),
            do: advance_watermark!(state, new_cursor)

          :ok
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)

    if Enum.any?(export_results, &match?({:error, _}, &1)) do
      {:error, :export_incomplete}
    else
      :ok
    end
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
