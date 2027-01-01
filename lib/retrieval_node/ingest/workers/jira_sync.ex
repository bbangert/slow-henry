defmodule RetrievalNode.Ingest.Workers.JiraSync do
  @moduledoc """
  Watermark-driven "discover work" job for a Jira project. Append-only, same
  shape as `Ingest.Workers.RepoSync`/`DriveSync`: fetches issues resolved
  since the stored `resolutiondate_watermark` and stages one raw
  `pending_chunks` row per issue — never touches `chunks` directly.
  `Ingest.SourceOwner` is the only process that does. No removal path today
  (Jira issues aren't removed the way a git path or Drive doc is) — but an
  issue whose text comes back binary (`Chunking.binary_content?/1`, a
  defensive check; Jira's own ADF text extraction shouldn't produce this)
  still stages a deletion entry rather than being silently dropped by
  `PendingChunks.insert_raw_all/1`'s own binary guard, so any previously
  indexed chunks for it get reconciled away.

  Staging the rows and advancing the watermark happen in ONE
  `Repo.transaction` (a plain write — this job's `unique` window on
  `source_id` makes it the sole writer of its cursor). After commit,
  `Ingest.SourceOwner.notify/1` wakes (or starts) the owner that applies the
  batch.

  `args["rechunk"]` (`Ingest.Rechunk`) first fetches every issue the source
  already holds again and stages it with `force: true`, one search page per run
  (`Ingest.Rechunk.checkpoint/2`), then syncs as usual — so it can replace a
  waiting plain sync without losing it.

  A 429 returns `{:snooze, seconds}` (parsed from `Retry-After`) so rate
  limits don't burn attempts.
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
  alias RetrievalNode.Ingest.{Jira, PendingChunks, Rechunk, SourceOwner}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # One search page per batch of keys.
  @rechunk_batch 50

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id} = args} = job) do
    source = Repo.get!(Source, source_id)

    if Source.syncable?(source) do
      if args["rechunk"], do: rechunk_and_sync(source, job), else: sync(source)
    else
      Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
      {:cancel, :ineligible}
    end
  end

  defp rechunk_and_sync(source, job) do
    {outcome, from} = restage(source, Map.get(job.args, "rechunk_from", ""))
    :ok = Rechunk.checkpoint(job, from)

    cond do
      outcome != :ok -> outcome
      from -> {:snooze, 1}
      true -> sync(source)
    end
  end

  # Stages one batch of the issues from `from` on. Returns the outcome and the
  # first key a later run still has to fetch, nil when none is left.
  defp restage(source, from) do
    source.id
    |> Ingest.issue_keys()
    |> Enum.filter(&(&1 >= from))
    |> Enum.sort()
    |> Enum.split(@rechunk_batch)
    |> case do
      {[], []} -> {:ok, nil}
      {keys, rest} -> restage(source, keys, List.first(rest))
    end
  end

  defp restage(source, keys, next) do
    case Jira.fetch_keys(keys) do
      {:ok, issues} ->
        # A moved issue answers to its old key under its new one: staging that
        # would index it a second time.
        rows =
          for issue <- issues,
              issue.key in keys,
              do: source |> raw_row(issue) |> Map.put(:force, true)

        {:ok, _ids} = PendingChunks.insert_raw_all(rows)
        SourceOwner.notify(source.id)
        log_missing(source, keys -- Enum.map(issues, & &1.key))
        {:ok, next}

      {:error, {:not_configured, vars}} ->
        {not_configured(source, vars), hd(keys)}

      stop ->
        {stop, hd(keys)}
    end
  end

  defp log_missing(_source, []), do: :ok

  defp log_missing(source, keys) do
    Logger.warning(
      "source=#{source.name} rechunk: keeping the old chunks of issues the search " <>
        "didn't return (moved, deleted or hidden): #{Enum.join(keys, ", ")}"
    )
  end

  defp sync(%Source{id: source_id} = source) do
    state = get_or_create_sync_state(source_id)
    watermark = Map.get(state.cursor || %{}, "resolutiondate_watermark")

    case Jira.fetch_resolved(source.identifier, watermark) do
      {:ok, []} ->
        # No newly-resolved issues, but the sync succeeded — refresh
        # last_synced_at (watermark unchanged) so status doesn't read stale.
        mark_synced!(state)
        SourceOwner.notify(source.id)
        :ok

      {:ok, issues} ->
        ingest(source, state, issues)

      {:snooze, seconds} ->
        {:snooze, seconds}

      {:error, {:not_configured, vars}} ->
        not_configured(source, vars)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ingest(source, state, issues) do
    rows = Enum.map(issues, &raw_row(source, &1))

    new_watermark =
      issues
      |> Enum.map(& &1.resolutiondate)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> nil end)

    {:ok, :ok} =
      Repo.transaction(
        fn ->
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          advance_watermark!(state, new_watermark)
          :ok
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
    :ok
  end

  defp raw_row(source, issue) do
    if Chunking.binary_content?(issue.text) do
      deletion_row(source, issue)
    else
      %{
        source: "jira",
        source_id: source.id,
        source_type: "jira_project",
        # Flattened ADF, not markdown: `#` is not a heading here.
        lang: "text",
        natural_key: "jira:#{issue.key}",
        content_hash: :crypto.hash(:sha256, issue.text) |> Base.encode16(case: :lower),
        raw_content: issue.text,
        metadata: %{"issue_key" => issue.key, "resolutiondate" => issue.resolutiondate}
      }
    end
  end

  defp deletion_row(source, issue) do
    %{
      source: "jira",
      source_id: source.id,
      source_type: "jira_project",
      natural_key: "jira:#{issue.key}",
      metadata: %{"issue_key" => issue.key},
      status: "deleted"
    }
  end

  defp mark_synced!(state) do
    state
    |> SyncState.changeset(%{status: :idle, last_synced_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  # No new watermark (Jira returned only issues without a resolutiondate) — still
  # refresh last_synced_at so a sync that staged work doesn't read stale.
  defp advance_watermark!(state, nil), do: mark_synced!(state)

  defp advance_watermark!(state, watermark) do
    state
    |> SyncState.changeset(%{
      cursor: Map.put(state.cursor || %{}, "resolutiondate_watermark", watermark),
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
      "source=#{source.name} not synced: credentials missing, set #{Enum.join(vars, ", ")}"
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
