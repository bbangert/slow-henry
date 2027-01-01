defmodule RetrievalNode.Ingest.Workers.DriveSync do
  @moduledoc """
  Discovery job for the Google Drive source. Append-only, same shape as
  `Ingest.Workers.RepoSync`: it exports Docs to markdown and stages them as
  `pending_chunks` rows (`natural_key: "drive:<doc_id>"`), or stages a deletion
  entry (`status: "deleted"`), and never touches `chunks`.
  `Ingest.SourceOwner` is the only process that does (see its moduledoc).

  `Ingest.DrivePolicy` says which Docs are to be indexed. Every file this job
  meets gets the same treatment (`ingest/2`): exported when it is indexable and
  its modified time or name isn't the one held, staged for deletion when it is
  held and no longer indexable, and left alone otherwise. It meets them in two
  ways:

    * the **changes** feed, every run: what was touched since the cursor;
    * a **full pass**, daily and for a new scope: everything in scope is listed,
      then each Doc the source holds is looked up. This is the backfill, and it
      catches what the feed doesn't report, like the contents of a folder moved
      out of scope. A Doc is only ever dropped because Drive answered for that
      very Doc, never for being missing from a listing. The feed's cursor is
      taken before the first pass, so an edit made during it isn't lost.

  ## Bounded runs

  Lifeline rescues a job after 20 minutes, which would start a second copy, so a
  run stops after `@run_ms` and snoozes to go on. Docs are staged one by one, and
  the position is the cursor in `sync_states` (one feed page at a time) plus, in
  the job's args:

    * `"pass"`: the full pass under way: its `"scope"` and `"started_at"`, the
      listings left (`"todo"`, `"page"`), the held Doc to go on `"from"`, and
      whether a Doc `"failed"`;
    * `"tried"`: the files of the current page that are dealt with
      (id => hash of what Drive said of it).

  Losing it is harmless: the pass starts over, and skips what is held by then.

  ## Failures

  A rate limit snoozes the job, and a failed listing or feed request, or refused
  credentials, fail it. One Doc that can't be exported or looked up never does,
  or it would hold up all the others: it is logged and passed over, and what is
  indexed of it stays. If Drive refused it for good (`Drive.refused?/1`, such as
  an export over its 10 MB limit), the daily pass tries it again; if not, the
  next full pass is brought forward to an hour later.

  A source without a scope, from before `[drive]` in `sources.toml`, is not
  synced: its chunks stay as they are until the file takes it over.

  ## Re-chunking

  `args["rechunk"]` (`Ingest.Rechunk`) first exports every document the source
  already holds again, one batch per run (`Ingest.Rechunk.checkpoint/2`), then
  syncs as usual, so it can replace a waiting plain sync without losing it. A
  document that fails to export there keeps its old chunks and is logged; a
  batch in which nothing could be exported is not moved past, and fails the job
  (or snoozes it) to be retried.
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
  def perform(%Oban.Job{args: %{"source_id" => source_id} = args} = job) do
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

      args["rechunk"] ->
        rechunk_and_sync(source, scope, job, deadline)

      true ->
        sync(source, scope, job, deadline)
    end
  end

  defp run_ms, do: Application.get_env(:retrieval_node, :drive, [])[:run_ms] || @run_ms

  # --- re-chunk ----------------------------------------------------------------

  defp rechunk_and_sync(source, scope, job, deadline) do
    {outcome, from} = restage(source, Map.get(job.args, "rechunk_from", ""), deadline)
    job = Rechunk.checkpoint(job, from)

    cond do
      outcome != :ok -> outcome
      from -> {:snooze, 1}
      true -> sync(source, scope, job, deadline)
    end
  end

  # Stages one batch of the documents from `from` on. Returns the outcome and
  # the first document a later run still has to export, nil when none is left.
  defp restage(source, from, deadline) do
    docs = Ingest.drive_docs(source.id, from, @held_batch + 1)
    {exports, snooze} = export_all(source, Enum.take(docs, @held_batch), deadline)
    rows = for {:ok, row} <- exports, do: row

    {:ok, _ids} = PendingChunks.insert_raw_all(rows)
    SourceOwner.notify(source.id)

    failures = export_failures(exports)

    unconfigured = Enum.find_value(failures, &unconfigured_vars/1)

    outage? =
      rows == [] and Enum.any?(failures, fn {_id, reason} -> not Drive.refused?(reason) end)

    cond do
      unconfigured ->
        {not_configured(source, unconfigured), from}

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

  defp unconfigured_vars({_doc_id, {:not_configured, vars}}), do: vars
  defp unconfigured_vars(_failure), do: nil

  defp log_skipped(source, {doc_id, reason}) do
    Logger.warning(
      "source=#{source.name} rechunk: doc=#{doc_id} keeps its old chunks, " <>
        "export failed: #{inspect(reason)}"
    )
  end

  # Exports in order up to the first rate limit or the deadline, or twice the
  # time while nothing came through, so that a few slow documents don't pass for
  # an outage: {results, nil | snooze}.
  defp export_all(source, docs, deadline) do
    {results, snooze} =
      Enum.reduce_while(docs, {[], nil}, fn doc, {results, nil} ->
        case export(source, doc) do
          {:snooze, _} = snooze -> {:halt, {results, snooze}}
          {:error, reason} -> next({[{:error, {doc.doc_id, reason}} | results], nil}, deadline)
          result -> next({[result | results], nil}, deadline)
        end
      end)

    {Enum.reverse(results), snooze}
  end

  defp next({results, nil} = acc, deadline) do
    extra = if Enum.any?(results, &match?({:ok, _}, &1)), do: 0, else: run_ms()
    if expired?(deadline + extra), do: {:halt, acc}, else: {:cont, acc}
  end

  # --- sync --------------------------------------------------------------------

  # `run` is what a run works on; each step returns {outcome, run}, and an
  # outcome other than :ok ends the run. `:more` means time is up.
  defp sync(source, scope, job, deadline) do
    run = %{
      source: source,
      scope: scope,
      job: job,
      deadline: deadline,
      state: get_or_create_sync_state(source.id),
      pass: job.args["pass"],
      tried: job.args["tried"] || %{},
      # Folder ids => parents, looked up once per run.
      parents: %{}
    }

    {outcome, run} = run |> seed_cursor() |> then_step(&full_pass/1) |> then_step(&changes/1)
    finish(outcome, run)
  end

  defp then_step({:ok, run}, step), do: step.(run)
  defp then_step(stopped, _step), do: stopped

  defp finish(:ok, _run), do: :ok

  defp finish({:error, {:not_configured, vars}}, run), do: not_configured(run.source, vars)

  defp finish(outcome, run) do
    save_position(run)
    if outcome == :more, do: {:snooze, 1}, else: outcome
  end

  defp save_position(%{job: job} = run) do
    args = Map.drop(job.args, ["pass", "tried"])
    args = if run.pass, do: Map.put(args, "pass", run.pass), else: args
    args = if run.tried != %{}, do: Map.put(args, "tried", run.tried), else: args

    if args != job.args, do: {:ok, _job} = Oban.update_job(job, %{args: args})
  end

  defp seed_cursor(%{state: %{cursor: %{"start_page_token" => token}}} = run)
       when is_binary(token),
       do: {:ok, run}

  defp seed_cursor(run) do
    case Drive.start_page_token() do
      {:ok, token} -> {:ok, update_cursor!(run, %{"start_page_token" => token})}
      stop -> {stop, run}
    end
  end

  # --- full pass ---------------------------------------------------------------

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
  # anything, going back to that scope needs a pass too.
  defp start_pass(%{scope: scope} = run) do
    case included_listings(run.source, scope["include"]) do
      {:ok, included} ->
        own = for kind <- ["my_drive", "shared_with_me"], scope[kind], do: %{"kind" => kind}
        Logger.info("source=#{run.source.name} full pass started")

        pass = %{
          "scope" => scope,
          "started_at" => from_now(0),
          "todo" => own ++ included,
          "page" => nil,
          "from" => "",
          "failed" => false
        }

        run = update_cursor!(run, %{"full_pass_due" => nil, "scope" => nil})
        list(%{run | pass: pass, tried: %{}})

      stop ->
        {stop, run}
    end
  end

  # An include that can't be read mustn't stop the rest from being synced. The
  # Docs held from it are looked up like any others.
  defp included_listings(source, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, listings} ->
      case included_listing(source, id) do
        {:ok, found} -> {:cont, {:ok, listings ++ found}}
        stop -> {:halt, stop}
      end
    end)
  end

  defp included_listing(source, id) do
    case Drive.include_listing(id) do
      {:ok, listing} -> {:ok, [listing]}
      {:error, reason} = error -> if unreadable?(source, id, reason), do: {:ok, []}, else: error
      snooze -> snooze
    end
  end

  defp unreadable?(source, id, reason) do
    unreadable? = reason == :not_a_folder or Drive.refused?(reason)

    if unreadable? do
      Logger.warning(
        "source=#{source.name} include #{id} passed over, not a shared drive or " <>
          "folder this account can see: #{inspect(reason)}"
      )
    end

    unreadable?
  end

  defp list(%{pass: %{"todo" => []}} = run), do: check_held(run)

  defp list(%{pass: %{"todo" => [listing | rest], "page" => page}} = run) do
    case Drive.list(listing, page) do
      {:ok, %{files: files, folders: folders, next: next}} ->
        todo = if next, do: [listing | rest ++ folders], else: rest ++ folders

        run
        |> ingest(Enum.map(files, &{&1.doc_id, &1}))
        |> then_step(fn run ->
          pass = %{run.pass | "todo" => todo, "page" => next}
          go_on(%{run | pass: pass, tried: %{}}, &list/1)
        end)

      # A listing's page tokens only last some hours: the retry starts it again.
      {:error, {:drive_http, 400, _body}} = error when is_binary(page) ->
        {error, %{put_in(run.pass["page"], nil) | tried: %{}}}

      stop ->
        {stop, run}
    end
  end

  # Everything in scope has been met by now; what the source holds besides is
  # only dropped if Drive says so, one document at a time.
  defp check_held(%{pass: %{"from" => nil} = pass} = run) do
    Logger.info("source=#{run.source.name} full pass done")
    in_s = if pass["failed"], do: @full_pass_retry_s, else: @full_pass_every_s
    done = %{"full_pass_due" => from_now(in_s), "scope" => pass["scope"]}
    {:ok, update_cursor!(%{run | pass: nil}, done)}
  end

  defp check_held(%{pass: %{"from" => from}} = run) do
    {held, later} =
      run.source.id |> Ingest.drive_docs(from, @held_batch + 1) |> Enum.split(@held_batch)

    {outcome, run, files, left} = look_up(run, held, [])
    from = Enum.find_value(left ++ later, & &1.doc_id)

    run
    |> ingest(files)
    |> then_step(fn run ->
      run = %{put_in(run.pass["from"], from) | tried: %{}}
      if outcome == :ok, do: go_on(run, &check_held/1), else: {outcome, run}
    end)
  end

  # Looks the documents up in order until the run has to stop or time is up.
  # Returns the outcome, the run, what was found and the documents left.
  defp look_up(run, [], files), do: {:ok, run, files, []}

  defp look_up(run, [%{doc_id: id} = doc | rest], files) do
    case Drive.get_file(id) do
      {:ok, file} -> look_up_next(run, rest, [{id, file} | files])
      {:error, {:drive_http, 404, _body}} -> look_up_next(run, rest, [{id, nil} | files])
      stop -> stop |> pass_over(run, id) |> looked_up(doc, rest, files)
    end
  end

  defp look_up_next(run, rest, files),
    do: if(expired?(run.deadline), do: {:ok, run, files, rest}, else: look_up(run, rest, files))

  defp looked_up({:ok, run}, _doc, rest, files), do: look_up_next(run, rest, files)
  defp looked_up({stop, run}, doc, rest, files), do: {stop, run, files, [doc | rest]}

  # --- changes -----------------------------------------------------------------

  # The next page's token is as good a cursor as the one for future changes, so
  # every page is moved past as soon as it is dealt with.
  defp changes(%{state: %{cursor: %{"start_page_token" => token}}} = run) do
    case Drive.changes(token) do
      {:ok, %{files: files, next: next, last?: last?}} ->
        run |> ingest(files) |> then_step(&page_done(&1, next, last?))

      stop ->
        {stop, run}
    end
  end

  defp page_done(run, next, true = _last?) do
    synced = %{last_synced_at: DateTime.utc_now()}
    {:ok, update_cursor!(%{run | tried: %{}}, %{"start_page_token" => next}, synced)}
  end

  defp page_done(run, next, false) do
    run = update_cursor!(%{run | tried: %{}}, %{"start_page_token" => next})
    go_on(run, &changes/1)
  end

  # --- one page of files -------------------------------------------------------

  # Brings the index in line with `files`, a list of {doc_id, file | nil}, one at
  # a time: each is dealt with, and noted as such, before time is checked.
  defp ingest(run, files) do
    held = Ingest.drive_docs_by_id(run.source.id, Enum.map(files, &elem(&1, 0)))

    files
    |> Enum.reject(fn {id, file} -> run.tried[id] == version(file) end)
    |> Enum.reduce_while({:ok, run}, fn {id, file}, {:ok, run} ->
      case ingest_file(run, id, file, held[id]) do
        {:ok, run} -> on_time(put_in(run.tried[id], version(file)))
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
      stop ->
        pass_over(stop, run, id)
    end
  end

  defp indexable(run, nil), do: {:ok, false, run.parents}

  defp indexable(run, file),
    do: DrivePolicy.indexable(file, run.scope, run.parents, &parents_of/1)

  # A folder that is gone, or hidden from the account, has no parents to show.
  defp parents_of(folder_id) do
    case Drive.get_file(folder_id) do
      {:ok, folder} -> {:ok, folder.parents}
      {:error, {:drive_http, 404, _body}} -> {:ok, []}
      stop -> stop
    end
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

  defp pass_over({:snooze, _seconds} = snooze, run, _doc_id), do: {snooze, run}

  # During a full pass, the next one is scheduled when it is done.
  defp retry_soon(%{pass: nil, state: %{cursor: %{"full_pass_due" => due}}} = run),
    do: update_cursor!(run, %{"full_pass_due" => min(due, from_now(@full_pass_retry_s))})

  defp retry_soon(run), do: put_in(run.pass["failed"], true)

  # --- rows --------------------------------------------------------------------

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

  # --- state -------------------------------------------------------------------

  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline
  defp go_on(run, step), do: if(expired?(run.deadline), do: {:more, run}, else: step.(run))

  # Retrying can't help until the server restarts with credentials. Cancelling
  # records the reason on the job and leaves `last_synced_at` alone; the next
  # cron tick tries again.
  defp not_configured(source, vars) do
    Logger.warning(
      "source=#{source.name} not synced: credentials missing, set #{Enum.join(vars, ", ")} (or DRIVE_ACCESS_TOKEN)"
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
