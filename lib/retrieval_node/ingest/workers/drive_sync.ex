defmodule RetrievalNode.Ingest.Workers.DriveSync do
  @moduledoc """
  Discovery job for the Google Drive source. Append-only, same shape as
  `Ingest.Workers.RepoSync`: it exports Docs to markdown and stages them as
  `pending_chunks` rows (`natural_key: "drive:<doc_id>"`), or stages a deletion
  entry (`status: "deleted"`), and never touches `chunks`.
  `Ingest.SourceOwner` is the only process that does (see its moduledoc).

  A file this job meets is exported when it is to be indexed
  (`Ingest.DrivePolicy`) and its modified time or name isn't the one held, and
  staged for deletion when it is held and no longer to be indexed. It meets them
  in two ways:

    * the **changes** feed, every run: what was touched since the cursor;
    * a **full pass**, daily and for a new scope: everything in scope is listed,
      then each Doc held that wasn't met is looked up. This is the backfill, and
      catches what the feed doesn't report, like the contents of a folder moved
      out of scope. A Doc is only dropped because Drive answered for that very
      Doc, never for being missing from a listing. The feed's cursor is taken
      before the first pass, so an edit made during it isn't lost.

  ## Bounded runs

  Lifeline rescues a job after 20 minutes, which would start a second copy, so a
  run stops after `@run_ms` and snoozes to go on. Docs are staged one by one, and
  the position is the cursor in `sync_states` plus, in the job's args:

    * `"pass"`: the full pass under way: its `"scope"`, the listings left
      (`"todo"`, `"page"`), the Docs `"met"` in them, the held Doc to go on
      `"from"`, and whether a Doc `"failed"`;
    * `"tried"`: the files dealt with (id => hash of what Drive said of it) `"of"`
      a page, and of that page only;
    * `"parents"`: the folders looked up, if the run stopped on its way up from a
      Doc.

  Losing it is harmless: the pass starts over, and skips what is held by then.

  All of it belongs to one Google account (the cursor's `"account"`). When another
  one is connected everything starts over, and its full pass drops the Docs that it
  can't see.

  ## Failures

  A rate limit snoozes the job, and a failed listing or feed request, or refused
  credentials, fail it. One Doc that can't be exported or looked up never does,
  or it would hold up all the others: it is logged and passed over, and what is
  indexed of it stays. The next full pass tries it again, and is brought forward
  to an hour later unless Drive refused it for good (`Drive.refused?/1`).

  A source without a scope, from before `[drive]` in `sources.toml`, is not
  synced: its chunks stay as they are until the file takes it over. Nor is one
  whose label filters can't be resolved (`Drive.label_filters/1`), which every run
  does first: nothing is exported or dropped by a filter that isn't understood. The
  scope holds them resolved, so one that comes to mean something else is a new
  scope. A label put on a Doc may not show in the feed: the full pass sees it.

  ## Re-chunking

  `args["rechunk"]` (`Ingest.Rechunk`) first exports every document the source
  already holds again, one batch per run (`Ingest.Rechunk.checkpoint/2`), then
  syncs as usual, so it can replace a waiting plain sync without losing it. A
  document that fails to export there keeps its old chunks and is logged; a
  batch in which nothing could be exported, or whose credentials were refused, is
  not moved past, and fails the job (or snoozes it) to be retried. With label filters, each document is looked up
  first, and dropped instead of exported if it no longer passes.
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
  alias RetrievalNode.Ingest.{Drive, DrivePolicy, PendingChunks, Rechunk, SourceOwner}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # Overrun by at most the request under way, so far from Lifeline's rescue.
  @run_ms :timer.minutes(5)
  @full_pass_every_s 24 * 60 * 60
  @full_pass_retry_s 60 * 60
  # Held documents re-chunked per run, or looked up at a time by a full pass.
  @held_batch 50

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id}} = job) do
    source = Repo.get!(Source, source_id)
    scope = DrivePolicy.scope(source.config)
    deadline = System.monotonic_time(:millisecond) + run_ms()

    cond do
      not Source.syncable?(source) ->
        Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
        {:cancel, :ineligible}

      is_nil(scope) ->
        Logger.warning(
          "source=#{source.name} not synced: it has no scope. Declare [drive] in " <>
            "sources.toml, which takes this source over with its chunks"
        )

        {:cancel, :no_scope}

      true ->
        # Before the first request: one connected from here on counts as a change.
        judge_and_sync(source, scope, job, deadline, Drive.account())
    end
  end

  # Nothing is exported, for a re-chunk either, before the filters are resolved.
  defp judge_and_sync(source, scope, job, deadline, account) do
    case resolve_labels(scope) do
      {:ok, scope} ->
        if job.args["rechunk"],
          do: rechunk_and_sync(source, scope, job, deadline, account),
          else: sync(source, scope, job, deadline, account)

      stop ->
        SourceOwner.notify(source.id)
        stopped(stop, source)
    end
  end

  defp resolve_labels(%{"labels" => filters} = scope) do
    with {:ok, resolved} <- Drive.label_filters(filters),
         do: {:ok, %{scope | "labels" => resolved}}
  end

  defp resolve_labels(scope), do: {:ok, scope}

  defp run_ms, do: Application.get_env(:retrieval_node, :drive, [])[:run_ms] || @run_ms

  defp rechunk_and_sync(source, scope, job, deadline, account) do
    {outcome, from} = restage(source, scope, Map.get(job.args, "rechunk_from", ""), deadline)
    job = Rechunk.checkpoint(job, from)

    cond do
      outcome != :ok -> outcome
      from -> {:snooze, 1}
      true -> sync(source, scope, job, deadline, account)
    end
  end

  # Stages one batch of the documents from `from` on. Returns the outcome and
  # the first document a later run still has to export, nil when none is left.
  defp restage(source, scope, from, deadline) do
    docs = Ingest.drive_docs(source.id, from, @held_batch + 1)
    {exports, snooze} = export_all(source, scope, Enum.take(docs, @held_batch), deadline)
    rows = for {:ok, row} <- exports, do: row

    {:ok, _ids} = PendingChunks.insert_raw_all(rows)
    SourceOwner.notify(source.id)

    failures = export_failures(exports)

    blocked =
      Enum.find_value(failures, fn {_id, reason} ->
        if Drive.unauthorized?(reason), do: {:error, reason}
      end)

    outage? =
      rows == [] and Enum.any?(failures, fn {_id, reason} -> not Drive.refused?(reason) end)

    cond do
      blocked ->
        {stopped(blocked, source), from}

      # Nothing came through: an outage, not one bad document. Stay here.
      outage? ->
        {snooze || {:error, :export_incomplete}, from}

      true ->
        Enum.each(failures, &log_skipped(source, &1))
        # The first document not tried: the rate-limited one, or the next batch's.
        {snooze || :ok, docs |> Enum.drop(length(exports)) |> Enum.find_value(& &1.doc_id)}
    end
  end

  # A document gone since it was indexed is the sync's to remove.
  defp export_failures(exports) do
    for {:error, {_id, reason} = failure} <- exports,
        not match?({:drive_http, 404, _}, reason),
        do: failure
  end

  defp log_skipped(source, {doc_id, reason}) do
    Logger.warning(
      "source=#{source.name} rechunk: doc=#{doc_id} keeps its old chunks, " <>
        "export failed: #{inspect(reason)}"
    )
  end

  # Exports in order up to the first rate limit, the first error every other export
  # would fail with too, or the deadline, or twice the
  # time while nothing came through, so that a few slow documents don't pass for
  # an outage: {results, nil | snooze}.
  defp export_all(source, scope, docs, deadline) do
    {results, snooze} =
      Enum.reduce_while(docs, {[], nil}, fn doc, {results, nil} ->
        case export_held(source, scope, doc) do
          {:snooze, _} = snooze -> {:halt, {results, snooze}}
          {:error, reason} -> failed(reason, doc, results, deadline)
          result -> next({[result | results], nil}, deadline)
        end
      end)

    {Enum.reverse(results), snooze}
  end

  defp failed(reason, doc, results, deadline) do
    acc = {[{:error, {doc.doc_id, reason}} | results], nil}
    if Drive.unauthorized?(reason), do: {:halt, acc}, else: next(acc, deadline)
  end

  # Whether a held document is in scope is left to the sync that follows, but its
  # labels may have been changed to keep this very text out of the index.
  defp export_held(source, scope, doc) do
    with {:ok, allowed?} <- labels_pass(scope, doc) do
      if allowed?, do: export(source, doc), else: {:ok, deletion_row(source, doc.doc_id)}
    end
  end

  defp labels_pass(scope, doc) do
    case DrivePolicy.label_ids(scope) do
      [] ->
        {:ok, true}

      ids ->
        with {:ok, file} <- Drive.get_file(doc.doc_id, ids),
             do: {:ok, DrivePolicy.labels_pass?(file, scope)}
    end
  end

  defp next({results, nil} = acc, deadline) do
    extra = if Enum.any?(results, &match?({:ok, _}, &1)), do: 0, else: run_ms()
    if expired?(deadline + extra), do: {:halt, acc}, else: {:cont, acc}
  end

  # `run` is what a run works on; each step returns {outcome, run}, and an
  # outcome other than :ok ends the run. `:more` means time is up.
  defp sync(source, scope, job, deadline, account) do
    run = %{
      account: account,
      source: source,
      scope: scope,
      job: job,
      deadline: deadline,
      state: get_or_create_sync_state(source.id),
      pass: job.args["pass"],
      tried: job.args["tried"],
      # Folder ids => parents, looked up once per run.
      parents: job.args["parents"] || %{},
      walked: nil
    }

    {outcome, run} =
      run |> for_account() |> seed_cursor() |> then_step(&full_pass/1) |> then_step(&changes/1)

    outcome = if outcome == :ok and account_changed?(run), do: :more, else: outcome

    # Even if nothing was staged: an earlier notification may have been lost, and
    # rows that wait count as held, so nothing would stage them again.
    SourceOwner.notify(source.id)
    finish(outcome, run)
  end

  defp then_step({:ok, run}, step), do: step.(run)
  defp then_step(stopped, _step), do: stopped

  defp finish(:ok, _run), do: :ok

  defp finish({:error, {:not_configured, _vars}} = error, run), do: stopped(error, run.source)

  defp finish(outcome, run) do
    save_position(run)
    if outcome == :more, do: {:snooze, 1}, else: outcome
  end

  defp stopped({:error, {:not_configured, vars}}, source), do: not_configured(source, vars)

  # Like missing credentials: it takes someone to fix it, then the next tick does.
  defp stopped({:error, {:label_filters, problem} = reason}, source) do
    Logger.warning("source=#{source.name} not synced: include_labels: #{problem}")
    {:cancel, reason}
  end

  defp stopped(outcome, _source), do: outcome

  defp save_position(%{job: job} = run) do
    position = %{"pass" => run.pass, "tried" => run.tried, "parents" => run.walked}

    args =
      for {key, value} <- position, reduce: job.args do
        args -> if value, do: Map.put(args, key, value), else: Map.delete(args, key)
      end

    if args != job.args, do: {:ok, _job} = Oban.update_job(job, %{args: args})
  end

  # A cursor that doesn't say whose it is counts as another account's: the pass costs
  # little, and a wrong guess would leave Docs out.
  defp for_account(%{account: account, state: %{cursor: cursor}} = run) do
    if account == nil or cursor["account"] == account do
      run
    else
      Logger.info("source=#{run.source.name} Google account not seen before: starting over")
      run = %{run | pass: nil, tried: nil, parents: %{}}
      # The job's position goes first: a run that dies in between finds the old
      # account still in the cursor, and starts over again.
      save_position(run)
      cursor = %{"start_page_token" => nil, "full_pass_due" => nil, "scope" => nil}
      update_cursor!(run, Map.put(cursor, "account", account))
    end
  end

  # Every request uses the account connected just then, so one that was connected
  # during the run answered a part of it. The next run starts over at once. A run that
  # failed is tried again anyway.
  defp account_changed?(run), do: Drive.account() not in [nil, run.account]

  defp seed_cursor(%{state: %{cursor: %{"start_page_token" => token}}} = run)
       when is_binary(token),
       do: {:ok, run}

  defp seed_cursor(run) do
    case Drive.start_page_token() do
      {:ok, token} -> {:ok, update_cursor!(run, %{"start_page_token" => token})}
      stop -> {stop, run}
    end
  end

  defp full_pass(%{scope: scope} = run) do
    cond do
      not full_pass_due?(run) -> {:ok, %{run | pass: nil}}
      match?(%{"scope" => ^scope}, run.pass) -> list(run)
      true -> start_pass(run)
    end
  end

  # Both are UTC timestamps in one format, so they compare as strings.
  defp full_pass_due?(%{state: %{cursor: %{"full_pass_due" => due, "scope" => scope}}} = run)
       when is_binary(due),
       do: scope != run.scope or due <= from_now(0)

  defp full_pass_due?(_run), do: true

  defp from_now(seconds),
    do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_iso8601()

  # The scope last passed is forgotten first: once this pass has changed
  # anything, going back to that scope needs a pass too. So is what was tried,
  # which was decided by another scope.
  defp start_pass(%{scope: scope} = run) do
    Logger.info("source=#{run.source.name} full pass started")
    own = for kind <- ["my_drive", "shared_with_me"], scope[kind], do: %{"kind" => kind}
    included = for id <- scope["include"], do: %{"kind" => "include", "id" => id}

    pass = %{
      "scope" => scope,
      "todo" => own ++ included,
      "page" => nil,
      "met" => %{},
      "from" => "",
      "failed" => false
    }

    run = update_cursor!(run, %{"full_pass_due" => nil, "scope" => nil})
    list(%{run | pass: pass, tried: nil})
  end

  # An include that can't be read mustn't stop the rest from being synced. The
  # Docs held from it are looked up like any others.
  defp included_listing(source, id) do
    with {:error, reason} = error <- Drive.include_listing(id) do
      if reason == :not_a_folder or Drive.refused?(reason) do
        Logger.warning(
          "source=#{source.name} include #{id} passed over, not a shared drive or " <>
            "folder this account can see: #{inspect(reason)}"
        )

        {:ok, nil}
      else
        error
      end
    end
  end

  defp list(%{pass: %{"todo" => []}} = run), do: check_held(run)

  defp list(%{pass: %{"todo" => [%{"kind" => "include", "id" => id} | rest]}} = run) do
    case included_listing(run.source, id) do
      {:ok, found} -> go_on(put_in(run.pass["todo"], List.wrap(found) ++ rest), &list/1)
      stop -> {stop, run}
    end
  end

  defp list(%{pass: %{"todo" => [listing | _rest], "page" => token}} = run) do
    case Drive.list(listing, token, DrivePolicy.label_ids(run.scope)) do
      {:ok, page} ->
        files = for file <- page.files, do: {file.doc_id, file}
        run |> ingest([listing, token], files) |> then_step(&listed(&1, page))

      # A listing's page tokens only last some hours: the retry starts it again.
      {:error, {:drive_http, 400, _body}} = error when is_binary(token) ->
        {error, put_in(run.pass["page"], nil)}

      stop ->
        {stop, run}
    end
  end

  defp listed(%{pass: %{"todo" => [listing | rest], "met" => met} = pass} = run, page) do
    todo = if page.next, do: [listing | rest], else: rest
    met = for file <- page.files, into: met, do: {file.doc_id, true}
    pass = %{pass | "todo" => todo ++ page.folders, "page" => page.next, "met" => met}
    go_on(%{run | pass: pass}, &list/1)
  end

  # Everything in scope should be met by now; what the source holds besides is
  # only dropped if Drive says so, one document at a time.
  defp check_held(%{pass: %{"from" => nil} = pass} = run) do
    Logger.info("source=#{run.source.name} full pass done")
    in_s = if pass["failed"], do: @full_pass_retry_s, else: @full_pass_every_s
    done = %{"full_pass_due" => from_now(in_s), "scope" => pass["scope"]}
    {:ok, update_cursor!(%{run | pass: nil}, done)}
  end

  defp check_held(%{pass: %{"from" => from}} = run) do
    case Ingest.drive_docs(run.source.id, from, @held_batch + 1) do
      [] -> check_held(put_in(run.pass["from"], nil))
      docs -> check_each(run, Enum.take(docs, @held_batch), docs)
    end
  end

  # Each Doc is moved past as soon as it is dealt with.
  defp check_each(run, [], _docs), do: check_held(run)

  defp check_each(run, [held | rest], [_held | later]) do
    case check(run, held) do
      {:ok, run} ->
        run = put_in(run.pass["from"], Enum.find_value(later, & &1.doc_id))
        go_on(run, &check_each(&1, rest, later))

      stopped ->
        stopped
    end
  end

  defp check(%{pass: %{"met" => met}} = run, %{doc_id: id}) when is_map_key(met, id),
    do: {:ok, run}

  defp check(run, %{doc_id: id} = held) do
    case Drive.get_file(id, DrivePolicy.label_ids(run.scope)) do
      {:ok, file} -> ingest_file(run, id, file, held)
      {:error, {:drive_http, 404, _body}} -> ingest_file(run, id, nil, held)
      stop -> pass_over(stop, run, id)
    end
  end

  # The next page's token is as good a cursor as the one for future changes, so
  # every page is moved past as soon as it is dealt with.
  defp changes(%{state: %{cursor: %{"start_page_token" => token}}} = run) do
    case Drive.changes(token, DrivePolicy.label_ids(run.scope)) do
      {:ok, %{files: files, next: next, last?: last?}} ->
        run |> ingest(token, files) |> then_step(&page_done(&1, next, last?))

      stop ->
        {stop, run}
    end
  end

  defp page_done(run, next, true = _last?) do
    synced = %{last_synced_at: DateTime.utc_now()}
    {:ok, update_cursor!(run, %{"start_page_token" => next}, synced)}
  end

  defp page_done(run, next, false) do
    run |> update_cursor!(%{"start_page_token" => next}) |> go_on(&changes/1)
  end

  # Brings the index in line with `files`, a list of {doc_id, file | nil}, one at
  # a time: each is dealt with, and noted as such, before time is checked. `page`
  # is what was asked for to get them.
  defp ingest(run, page, files) do
    run =
      if run.tried["of"] == page, do: run, else: %{run | tried: %{"of" => page, "files" => %{}}}

    held = Ingest.drive_docs_by_id(run.source.id, Enum.map(files, &elem(&1, 0)))

    files
    |> Enum.reject(fn {id, file} -> run.tried["files"][id] == version(file) end)
    |> Enum.reduce_while({:ok, run}, fn {id, file}, {:ok, run} ->
      case ingest_file(run, id, file, held[id]) do
        {:ok, run} -> on_time(put_in(run.tried["files"][id], version(file)))
        stop -> {:halt, stop}
      end
    end)
  end

  # Everything that was decided on: a move, a share or the trash leave the
  # modified time alone.
  defp version(file), do: :erlang.phash2(file)

  defp on_time(run),
    do: if(expired?(run.deadline), do: {:halt, {:more, run}}, else: {:cont, {:ok, run}})

  defp ingest_file(run, id, file, held) do
    case indexable(run, file) do
      {:ok, true, parents} ->
        run = %{run | parents: parents}
        if current?(file, held), do: {:ok, run}, else: export_and_stage(run, file)

      {:ok, false, parents} ->
        if held, do: stage!(run.source, deletion_row(run.source, id))
        {:ok, %{run | parents: parents}}

      # Whether it is in scope can't be told: leave it as it is.
      {:stop, {:error, _reason} = error, parents} ->
        pass_over(error, %{run | parents: parents}, id)

      {:stop, stop, parents} ->
        {stop, %{run | parents: parents, walked: parents}}
    end
  end

  defp indexable(run, nil), do: {:ok, false, run.parents}

  defp indexable(run, file),
    do: DrivePolicy.indexable(file, run.scope, run.parents, &parents_of(run, &1, &2))

  # `known` is what was looked up so far. Out of time, the run stops here, but
  # not before it got one folder further.
  defp parents_of(run, folder_id, known) do
    if expired?(run.deadline) and map_size(known) > map_size(run.parents),
      do: :more,
      else: with({:ok, folder} <- Drive.get_file(folder_id), do: {:ok, folder.parents})
  end

  defp current?(file, held),
    do: held != nil and held.modified_time == file.modified_time and held.name == file.name

  defp export_and_stage(run, file) do
    case export(run.source, file) do
      {:ok, row} ->
        stage!(run.source, row)
        {:ok, run}

      {:error, {:drive_http, 404, _body}} ->
        stage!(run.source, deletion_row(run.source, file.doc_id))
        {:ok, run}

      stop ->
        pass_over(stop, run, file.doc_id)
    end
  end

  # One document's request failed. {:ok, run} to go on without it, unless every
  # other request would fail the same way. Logs the id only: a title may be
  # confidential.
  defp pass_over({:error, reason} = error, run, doc_id) do
    if Drive.unauthorized?(reason) do
      {error, run}
    else
      Logger.warning("source=#{run.source.name} doc=#{doc_id} passed over: #{inspect(reason)}")
      {:ok, if(Drive.refused?(reason), do: run, else: retry_soon(run))}
    end
  end

  defp pass_over(snooze_or_more, run, _doc_id), do: {snooze_or_more, run}

  # During a full pass, the next one is scheduled when it is done.
  defp retry_soon(%{pass: nil, state: %{cursor: %{"full_pass_due" => due}}} = run),
    do: update_cursor!(run, %{"full_pass_due" => min(due, from_now(@full_pass_retry_s))})

  defp retry_soon(run), do: put_in(run.pass["failed"], true)

  # `doc` is a file from Drive or a held document: both name what a row records.
  # Forced, because an edit that leaves the text alone (or a rename) still has to
  # reach the chunks' metadata, or the Doc would look outdated for good. Chunks
  # whose text is the same keep their embedding.
  defp export(source, doc) do
    with {:ok, text} <- Drive.export_doc(doc.doc_id) do
      if Chunking.binary_content?(text) do
        # Present but unstageable as text — reconcile away whatever chunks this
        # doc had under its previous (text) content instead of letting
        # insert_raw_all/1's own guard silently drop the row.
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
           metadata: metadata(doc),
           force: true
         }}
      end
    end
  end

  defp metadata(doc) do
    for key <- [:doc_id, :name, :modified_time, :url], value = doc[key], into: %{} do
      {Atom.to_string(key), value}
    end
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

  defp stage!(source, row) do
    {:ok, _ids} = PendingChunks.insert_raw_all([row])
    SourceOwner.notify(source.id)
  end

  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline
  defp go_on(run, step), do: if(expired?(run.deadline), do: {:more, run}, else: step.(run))

  # Retrying can't help until someone provides credentials. Cancelling
  # records the reason on the job and leaves `last_synced_at` alone; the next
  # cron tick tries again.
  defp not_configured(source, vars) do
    Logger.warning(
      "source=#{source.name} not synced: credentials missing, set #{Enum.join(vars, ", ")} " <>
        "(the refresh token can come from the settings page) or DRIVE_ACCESS_TOKEN"
    )

    {:cancel, {:not_configured, vars}}
  end

  # A plain write: this job's `unique` makes it the sole writer of its cursor.
  defp update_cursor!(%{state: state} = run, changes, attrs \\ %{}) do
    attrs = Map.merge(attrs, %{cursor: Map.merge(state.cursor || %{}, changes), status: :idle})
    %{run | state: state |> SyncState.changeset(attrs) |> Repo.update!()}
  end

  defp get_or_create_sync_state(source_id) do
    case Repo.get_by(SyncState, source_id: source_id) do
      nil -> Repo.insert!(%SyncState{source_id: source_id, cursor: %{}, status: :idle})
      state -> state
    end
  end
end
