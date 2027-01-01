defmodule RetrievalNode.Ingest.Workers.JiraSync do
  # Bounds one run. Above the moduledoc, which quotes it.
  @max_pages 50

  @moduledoc """
  Watermark-driven "discover work" job for a Jira project. Append-only, same
  shape as `Ingest.Workers.RepoSync`/`DriveSync`: pages through the issues
  resolved since the stored `resolutiondate_watermark` (`Ingest.Jira`) and
  stages one raw `pending_chunks` row per issue — never touches `chunks` directly.
  `Ingest.SourceOwner` is the only process that does. No removal path today
  (Jira issues aren't removed the way a git path or Drive doc is) — but an
  issue whose text comes back binary (`Chunking.binary_content?/1`, a
  defensive check; Jira's own ADF text extraction shouldn't produce this)
  still stages a deletion entry rather than being silently dropped by
  `PendingChunks.insert_raw_all/1`'s own binary guard, so any previously
  indexed chunks for it get reconciled away.

  Staging a page's rows and saving the cursor happen in ONE
  `Repo.transaction` (a plain write — this job's `unique` window on
  `source_id` makes it the sole writer of its cursor). After commit,
  `Ingest.SourceOwner.notify/1` wakes (or starts) the owner that applies the
  batch.

  ## The cursor

    * `resolutiondate_watermark` — the latest resolution date staged.
    * `resume` — while a pass is unfinished: the next page token (nil to ask for
      the first page again), and the watermark the pass started from (`since`,
      nil for a full backfill). A run takes at most
      #{@max_pages} pages; the next one continues there. The watermark alone
      can't do that: a pass starts a day before it, and more issues than one
      run takes may have been resolved within that day.
    * `fields` — the optional fields (`Ingest.Jira.optional_fields/0`) the
      stored issues were rendered with. When the source's differ, every issue
      is fetched again.
    * `account` — a hash of the site and the user all of this was read with. When
      another one is connected, every issue is fetched. A source is one project of
      the connected site, so an issue replaces the one that had its key on the old
      site. The other ones of the old site stay.

  `args["rechunk"]` (`Ingest.Rechunk`) first fetches every issue the source
  already holds again and stages it with `force: true`, one batch of keys per run
  (`Ingest.Rechunk.checkpoint/2`), then syncs as usual — so it can replace a
  waiting plain sync without losing it.

  A 429 returns `{:snooze, seconds}` (parsed from `Retry-After`) so rate
  limits don't burn attempts; the snoozed run continues from `resume`.

  A run is killed after 18 minutes, before Lifeline (20) would start a second
  one beside it.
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
  alias RetrievalNode.Jira.Credentials
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # Keys fetched again per run of a re-chunk.
  @rechunk_batch 50

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(18)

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
    Rechunk.checkpoint(job, from)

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
    |> Ingest.issue_keys(from, @rechunk_batch + 1)
    |> Enum.split(@rechunk_batch)
    |> case do
      {[], []} -> {:ok, nil}
      {keys, rest} -> restage(source, keys, List.first(rest))
    end
  end

  defp restage(source, keys, next) do
    case Jira.fetch_keys(keys, Jira.enabled_fields(source.config)) do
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

    case Credentials.get() do
      {:ok, credentials} -> sync(source, state, credentials)
      {:error, {:not_configured, vars}} -> not_configured(source, vars)
      error -> error
    end
  end

  defp sync(source, state, credentials) do
    fields = Jira.enabled_fields(source.config)
    cursor = cursor_for(state.cursor || %{}, fields, account(credentials))

    {since, page_token} =
      case cursor do
        %{"resume" => %{"since" => since, "page_token" => token}} -> {since, token}
        _ -> {cursor["resolutiondate_watermark"], nil}
      end

    run = %{
      # For the whole run, as the cursor belongs to them.
      credentials: credentials,
      state: state,
      cursor: cursor,
      fields: fields,
      since: since,
      page_token: page_token
    }

    pull(source, run, 1)
  end

  # Turning optional fields on or off changes every issue's text: start over.
  # The old watermark goes too, so an interrupted pass resumes inside the new one.
  # So it does for another site, or a user who may see other issues. A cursor that
  # doesn't say whose it is counts as another's.
  defp cursor_for(cursor, fields, account) do
    same? = cursor["account"] == account and Map.get(cursor, "fields", []) == fields

    if same?, do: cursor, else: %{"fields" => fields, "account" => account}
  end

  # Also where links go: the gateway's address alone doesn't tell.
  defp account(%Credentials{base_url: url, email: email} = credentials) do
    id = [url, 0, email, 0, Credentials.site_url(credentials) || ""]
    :sha256 |> :crypto.hash(id) |> Base.encode16() |> binary_part(0, 16)
  end

  defp pull(source, run, page) do
    %{credentials: credentials, since: since, page_token: token, fields: fields} = run

    case Jira.fetch_resolved_page(credentials, source.identifier, since, token, fields) do
      {:ok, issues, next} ->
        run = stage!(source, run, issues, next)

        cond do
          is_nil(next) ->
            :ok

          page >= @max_pages ->
            Logger.info("source=#{source.name} has more issues; the next sync continues")

          true ->
            pull(source, run, page + 1)
        end

      {:snooze, seconds} ->
        {:snooze, seconds}

      {:error, reason} ->
        failed(run, reason)
    end
  end

  # A page token Jira refused (expired, or issued for another query) or handed
  # back unchanged leads nowhere: drop it, so the retry starts the pass over. From
  # `since`, not the watermark, which would leave out the issues without a
  # resolution date that a backfill had not reached.
  defp failed(%{page_token: token} = run, reason) when is_binary(token) do
    if dead_token?(reason) do
      resume = %{"since" => run.since, "page_token" => nil}

      run.state
      |> SyncState.changeset(%{cursor: Map.put(run.cursor, "resume", resume)})
      |> Repo.update!()
    end

    {:error, reason}
  end

  defp failed(_run, reason), do: {:error, reason}

  # Refused credentials (401, 403) say nothing about the token.
  defp dead_token?(:repeated_page_token), do: true

  defp dead_token?({:jira_http, status, _body}),
    do: status in 400..499 and status not in [401, 403]

  defp dead_token?(_reason), do: false

  defp stage!(source, run, issues, next) do
    rows = Enum.map(issues, &raw_row(source, &1))
    cursor = advance(run.cursor, issues, run.since, next)

    {:ok, state} =
      Repo.transaction(
        fn ->
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          save_page!(run.state, cursor)
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
    %{run | state: state, cursor: cursor, page_token: next}
  end

  # The watermark never goes backwards: a pass starts a day before it.
  defp advance(cursor, issues, since, next) do
    dates = [cursor["resolutiondate_watermark"] | Enum.map(issues, & &1.resolutiondate)]

    cursor =
      case dates |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end) do
        nil -> cursor
        watermark -> Map.put(cursor, "resolutiondate_watermark", watermark)
      end

    resume(cursor, since, next)
  end

  # Only a pass that read its last page is over.
  defp resume(cursor, _since, nil), do: Map.delete(cursor, "resume")

  defp resume(cursor, since, token),
    do: Map.put(cursor, "resume", %{"since" => since, "page_token" => token})

  defp raw_row(source, issue) do
    if Chunking.binary_content?(issue.text) do
      deletion_row(source, issue)
    else
      %{
        source: "jira",
        source_id: source.id,
        source_type: "jira_project",
        lang: "markdown",
        natural_key: "jira:#{issue.key}",
        content_hash: content_hash(issue),
        raw_content: issue.text,
        metadata: issue.metadata
      }
    end
  end

  # An issue whose hash is the indexed one is skipped, so it covers what isn't in the
  # text too: the same issue on another site has another URL.
  defp content_hash(%{text: text, metadata: metadata}) do
    :sha256
    |> :crypto.hash([text, 0, :erlang.term_to_binary(metadata, [:deterministic])])
    |> Base.encode16(case: :lower)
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

  # Also for an empty page: a sync that found nothing new must not read stale.
  defp save_page!(state, cursor) do
    state
    |> SyncState.changeset(%{cursor: cursor, status: :idle, last_synced_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  # Retrying can't help until someone provides credentials. Cancelling
  # records the reason on the job and leaves `last_synced_at` alone; the next
  # cron tick tries again.
  defp not_configured(source, vars) do
    Logger.warning(
      "source=#{source.name} not synced: credentials missing, connect Jira on the " <>
        "settings page or set #{Enum.join(vars, ", ")}"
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
