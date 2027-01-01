defmodule RetrievalNode.Ingest.Workers.RepoSync do
  @moduledoc """
  Watermark-driven "discover work" job for a git source. Append-only: ensures
  the bare mirror is current, takes the `diff --raw` (`changed_entries`)
  between the stored `last_sha` and `HEAD`, and stages one `pending_chunks`
  row per changed file — a content row for an added/modified path, a
  **deletion entry** (`status: "deleted"`, no content) for a removed one.
  This job never touches `chunks`: `Ingest.SourceOwner` is the only process
  that does, and it applies these rows in arrival order (see its moduledoc).

  A present file whose new content is binary (`Chunking.binary_content?/1`)
  also stages a deletion entry, keyed on the same identity, instead of a
  content row — `PendingChunks.insert_raw_all/1`'s own binary guard would
  otherwise silently drop it, leaving any previously-indexed chunks for that
  file stuck in the index forever. A deletion entry reconciles them away when
  the owner applies it (a never-indexed binary file then reconciles zero
  rows — harmless).

  Staging the rows and advancing the watermark happen in ONE `Repo.transaction`,
  a plain write, not a compare-and-set. This job's lifetime `unique` (`period:
  :infinity`, active states) makes it the only active `RepoSync` of its source, so
  its own cursor keys can't change while it runs, however long it runs. Other keys
  can: `PullRequestSync`, `IssueSync` and `ReleaseSync` of the same source may run beside
  it. That is safe because each worker owns its keys, and `SyncCursor` merges only the ones being written. After
  commit, `Ingest.SourceOwner.notify/1` wakes (or starts) the owner that
  actually applies the batch. Even when `HEAD` is unchanged (`new_sha ==
  last_sha`), `notify/1` still fires — cheap, and it's what lets a previously
  failure-marked row get another look on every cron tick without this job
  needing to know anything about failure state.

  `perform/1` first re-checks `Source.syncable?/1`: a job queued before the
  source was deactivated or denied (or a retry) returns `{:cancel, :ineligible}`
  before touching the mirror, the sync state or the staging table.

  Two edge cases short-circuit before any staging happens:

    * An **empty repo** (no commits) resolves `HEAD` to `{:error, :empty_repo}` —
      logged and completed as a no-op; the watermark stays untouched so the next
      cron tick cheaply re-checks (see `GitMirror.head_sha/2`).
    * A **submodule (gitlink)** entry is filtered out by `GitMirror.changed_entries/3`
      before it ever reaches `show/3`. Defense in depth: if a per-file `show` still
      comes back a deterministic git error (`{:git, _code, _msg}`), that single file
      is skipped-and-logged rather than failing the whole job — a repo-level error
      (mirror missing, timeout) is a different reason and still propagates.

  `unique` on `source_id` collapses overlapping cron/webhook triggers for one repo.

  ## `exclude`

  Paths matching the source's `exclude` patterns (`Ingest.PathFilter`) are never
  staged. The cursor records the patterns the index was built with (`exclude`);
  when the source's differ, the sync also compares both lists over every path at
  `HEAD` and stages those that changed sides: a deletion entry for a path that is
  now excluded, its content for one that no longer is. Nothing else is read again.

  In the same way, a cursor without `raw_paths` is from before names that git quotes
  (`GitMirror`) were read right: the next sync stages those files, never indexed so far.

  ## `args["full"]` — graph backfill

  `"full" => true` (enqueued by `Ingest.force_full_resync_git_sources/0,1`)
  diffs `HEAD` against nil regardless of the stored cursor, so EVERY file in the
  repo is staged, each row tagged `force: true` (re-chunk/re-extract even
  though the content hash is unchanged; `FileIngest` reuses embeddings, so
  this is cheap). The watermark still advances to `HEAD`. A full job never
  short-circuits on `new_sha == last_sha`. The eligibility guard, the
  binary/generated/oversized skip rules and the unreadable-file handling all
  apply unchanged.

  The `unique` above is deliberately NOT keyed on `full`: a full sync is still
  the sole active sync for its source. `force_full_resync_git_sources` therefore
  inserts with `replace: [args: ...]` for the waiting states, upgrading a queued
  plain job to a full one in place; an `executing` job can't be replaced, so
  that source is reported busy and the backfill is re-run once it finishes.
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

  import Ecto.Query, only: [from: 2, subquery: 1, union: 2]

  require Logger

  alias RetrievalNode.Chunking
  alias RetrievalNode.Ingest.{GitHubDocs, GitMirror, PathFilter, PendingChunks}
  alias RetrievalNode.Ingest.{SourceOwner, SyncCursor}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source, SyncState}

  @lang_by_ext %{
    "py" => "python",
    "js" => "javascript",
    "jsx" => "javascript",
    "ts" => "typescript",
    "tsx" => "typescript",
    "go" => "go",
    "rs" => "rust",
    "rb" => "ruby",
    "java" => "java",
    "ex" => "elixir",
    "exs" => "elixir",
    # Not code: chunked by Chunking.MarkdownImpl — headings for markdown, line
    # packing for the rest. reStructuredText and AsciiDoc are "text": their
    # code samples would otherwise read as markdown headings (`# comment`).
    "md" => "markdown",
    "markdown" => "markdown",
    "mdx" => "markdown",
    "rst" => "text",
    "adoc" => "text",
    "txt" => "text",
    "yml" => "yaml",
    "yaml" => "yaml",
    "json" => "json",
    "toml" => "toml",
    "ini" => "ini",
    "cfg" => "ini",
    "conf" => "ini",
    "properties" => "properties",
    "tf" => "terraform",
    "tfvars" => "terraform",
    "hcl" => "terraform",
    "dockerfile" => "dockerfile"
  }

  # Extension-less files, by upper-cased name.
  @lang_by_name %{
    "README" => "markdown",
    "CHANGELOG" => "markdown",
    "CONTRIBUTING" => "markdown",
    "AUTHORS" => "text",
    "NOTICE" => "text",
    "LICENSE" => "text",
    "COPYING" => "text",
    "CODEOWNERS" => "text",
    "DOCKERFILE" => "dockerfile"
  }

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id} = args}) do
    source = Repo.get!(Source, source_id)

    if Source.syncable?(source) do
      sync(source, Map.get(args, "full", false))
    else
      Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
      {:cancel, :ineligible}
    end
  end

  defp sync(%Source{id: source_id} = source, full?) do
    sync_state = SyncCursor.state!(source_id)
    slug = repo_slug(source)
    cursor = sync_state.cursor || %{}
    last_sha = unless full?, do: cursor["last_sha"]
    exclude = Map.get(source.config || %{}, "exclude", [])
    # What decides which paths are indexed: the patterns, and whether quoted ones are.
    now = {exclude, true}
    before = {Map.get(cursor, "exclude", []), Map.get(cursor, "raw_paths", false)}

    with {:ok, _path} <- GitMirror.ensure_mirror(slug, source.identifier),
         {:ok, new_sha} <- GitMirror.head_sha(slug) do
      if new_sha == last_sha and before == now do
        # Nothing new, but the sync ran successfully — refresh last_synced_at
        # (cursor unchanged) so operational status doesn't read stale/never for a
        # quiet repo. Still notify: the owner may have staged work from a prior
        # run to drain.
        mark_synced!(sync_state)
        SourceOwner.notify(source.id)
        :ok
      else
        cursor = %{"last_sha" => new_sha, "exclude" => exclude, "raw_paths" => true}

        sync_changes(
          source,
          slug,
          {last_sha, new_sha},
          {before, now},
          {sync_state, cursor},
          full?
        )
      end
    else
      {:error, :empty_repo} ->
        Logger.info("source=#{source.name} repo has no commits yet — nothing to sync")
        :ok

      {:error, {:github_access, message} = reason} ->
        Logger.warning("source=#{source.name} not synced: #{message}")
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp sync_changes(source, slug, {last_sha, new_sha}, rules, {sync_state, cursor}, full?) do
    {_before, {exclude, _raw_paths}} = rules

    with {:ok, changed} <- GitMirror.changed_entries(slug, last_sha, new_sha),
         {:ok, moved} <- refiltered_entries(slug, last_sha, new_sha, rules),
         entries = changed |> drop_excluded(exclude) |> add_moved(moved),
         entries = Enum.reject(entries, fn {_status, path} -> GitHubDocs.virtual?(path) end),
         {:ok, rows} <- diff_rows(source, slug, entries, new_sha, full?) do
      stage_and_advance(
        source,
        sync_state,
        cursor,
        rows,
        reconciler(full?, source, slug, entries)
      )
    end
  end

  # Deletions stay, whatever the patterns: the file may have been indexed before
  # they excluded it.
  defp drop_excluded(entries, exclude) do
    filter = PathFilter.compile(exclude)

    Enum.reject(entries, fn {status, path} ->
      status != :deleted and PathFilter.excluded?(filter, path)
    end)
  end

  # A re-included file may have changed too: read and stage it once.
  defp add_moved(entries, moved) do
    present = for {status, path} <- entries, status != :deleted, into: MapSet.new(), do: path
    entries ++ Enum.reject(moved, fn {_status, path} -> MapSet.member?(present, path) end)
  end

  # The paths at HEAD that a change of the rules moved in or out of the index.
  # A sync from nothing lists every path already (and a full one reconciles).
  defp refiltered_entries(_slug, nil, _new_sha, _rules), do: {:ok, []}
  defp refiltered_entries(_slug, _last_sha, _new_sha, {same, same}), do: {:ok, []}

  defp refiltered_entries(slug, _last_sha, new_sha, {before, now}) do
    {before, now} = {included(before), included(now)}

    with {:ok, paths} <- GitMirror.changed_files(slug, nil, new_sha) do
      {:ok,
       Enum.flat_map(paths, fn path ->
         case {before.(path), now.(path)} do
           {false, true} -> [{:added, path}]
           {true, false} -> [{:deleted, path}]
           _ -> []
         end
       end)}
    end
  end

  # Without `raw_paths`, a name that git quotes was taken with its quotes, and not found.
  defp included({exclude, raw_paths}) do
    filter = PathFilter.compile(exclude)
    &(not PathFilter.excluded?(filter, &1) and (raw_paths or not (&1 =~ ~r/[^ -~]|["\\]/)))
  end

  defp reconciler(true, source, slug, entries),
    do: fn -> stale_deletion_rows(source, slug, entries) end

  defp reconciler(false, _source, _slug, _entries), do: nil

  # Deletions come from the diff status, NOT from probing `show` — a file that
  # still exists but is unreadable ({:error, :file_too_large}) must be skipped,
  # never mistaken for a deletion and pruned.
  defp diff_rows(source, slug, entries, new_sha, full?) do
    {deleted, present} = Enum.split_with(entries, fn {status, _} -> status == :deleted end)
    deletion_rows = Enum.map(deleted, fn {_status, path} -> deletion_row(source, slug, path) end)

    with {:ok, content_rows} <-
           build_rows(source, slug, Enum.map(present, &elem(&1, 1)), new_sha, full?) do
      {:ok, deletion_rows ++ content_rows}
    end
  end

  defp deletion_row(source, slug, path) do
    %{
      source: "git",
      source_id: source.id,
      source_type: "git_repo",
      repo: slug,
      natural_key: "repo:#{source.id}:#{path}",
      metadata: %{"path" => path},
      status: "deleted"
    }
  end

  # Stages this batch's rows AND saves the cursor, at new_sha, in ONE
  # transaction — insert_raw_all/1's own transaction nests inside (joins)
  # this one. The `{:ok, _} =` match makes the atomicity explicit: insert_raw_all
  # returns `{:ok, ids}` or raises (a raise already rolls the outer transaction
  # back), and should its contract ever return `{:error, _}`, the MatchError
  # aborts this transaction too — the watermark can never advance past rows that
  # didn't stage. So the whole thing is atomic: either every row this sync
  # discovered is durable AND the cursor reflects it, or (on any error)
  # neither happened and the next cron tick re-discovers the same diff.
  #
  # `reconcile`, when given, is called inside the transaction and returns extra
  # deletion rows (full mode: see stale_deletion_rows/3).
  defp stage_and_advance(source, sync_state, cursor, rows, reconcile) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          rows = if reconcile, do: reconcile.() ++ rows, else: rows
          if rows != [], do: {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          SyncCursor.put!(source.id, cursor)
          mark_synced!(sync_state)
          :ok
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
    :ok
  end

  # A full sync diffs HEAD against nothing, so it never sees a file removed
  # since the stored cursor — and advancing the cursor would hide it from every
  # later incremental diff. Instead, stage a deletion entry for every path the
  # source has indexed (applied `chunks`) or staged-but-unapplied (live raw
  # mailbox rows, which a deletion entry supersedes per natural_key) that is
  # absent from HEAD, or excluded (`head_entries` holds neither). Both sets come
  # from ONE statement (one snapshot) so the owner moving a row from mailbox to
  # chunks mid-read can't hide a path.
  # Paths present at HEAD are never touched here: skip rules (binary,
  # lockfile, oversized) already stage their own deletion in raw_row/5, so the
  # index follows the current rules; unreadable-but-present files stay as-is.
  # Virtual paths (`GitHubDocs`) belong to another worker.
  defp stale_deletion_rows(source, slug, head_entries) do
    at_head = MapSet.new(head_entries, &elem(&1, 1))

    chunk_paths =
      from c in Chunk,
        where: c.source_id == ^source.id,
        select: %{path: fragment("?->>'path'", c.metadata)}

    pending_paths =
      from p in PendingChunk,
        where: p.source_id == ^source.id and p.status == "raw",
        select: %{path: fragment("?->>'path'", p.metadata)}

    from(u in subquery(union(chunk_paths, ^pending_paths)), select: u.path)
    |> Repo.all()
    |> Enum.reject(&(is_nil(&1) or GitHubDocs.virtual?(&1) or MapSet.member?(at_head, &1)))
    |> Enum.map(&deletion_row(source, slug, &1))
  end

  # Writes no cursor: `sync_state` was read before this sync, and other workers
  # may have saved theirs since (`SyncCursor`).
  defp mark_synced!(sync_state) do
    sync_state
    |> SyncState.changeset(%{status: :idle, last_synced_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  # Build content rows, halting on any *unexpected* show error so the job retries
  # (nothing staged, watermark not advanced) rather than silently dropping the
  # file forever. Known non-indexable/deterministic-per-file cases are skipped
  # instead — the file exists (or, for a gitlink that slipped through, "exists"
  # in a sense `show` can't read), there's nothing a retry would fix.
  defp build_rows(source, slug, paths, new_sha, full?) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case raw_row(source, slug, path, new_sha, full?) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        :skip -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
  end

  # Lockfiles, minified bundles and other generated or oversized text add
  # thousands of useless chunks (one yarn.lock is ~550 KB) and monopolise the
  # shared embedding serving. Like binaries, they are staged as deletions so
  # chunks from a previous, smaller version get reconciled away.
  @skip_basenames ~w(yarn.lock package-lock.json pnpm-lock.yaml npm-shrinkwrap.json
                     mix.lock poetry.lock uv.lock Pipfile.lock Cargo.lock go.sum
                     Gemfile.lock composer.lock flake.lock .terraform.lock.hcl)
  @skip_suffixes ~w(.min.js .min.css .map .snap .svg)
  @max_indexed_bytes 256 * 1024

  @doc false
  def indexable?(path, content) do
    base = Path.basename(path)

    byte_size(content) <= @max_indexed_bytes and base not in @skip_basenames and
      not String.ends_with?(base, @skip_suffixes)
  end

  defp raw_row(source, slug, path, new_sha, full?) do
    case GitMirror.show(slug, path, new_sha) do
      {:ok, content} ->
        if Chunking.binary_content?(content) or not indexable?(path, content) do
          # The file is present but its new content can't be staged as text —
          # a deletion entry reconciles away whatever chunks it had under its
          # old (text) content instead of leaving them indexed forever.
          {:ok, deletion_row(source, slug, path)}
        else
          {:ok,
           %{
             source: "git",
             source_id: source.id,
             source_type: "git_repo",
             repo: slug,
             lang: lang_for(path),
             natural_key: "repo:#{source.id}:#{path}",
             content_hash: sha256(content),
             raw_content: content,
             metadata: %{"path" => path, "ref" => new_sha},
             force: full?
           }}
        end

      {:error, :file_too_large} ->
        :skip

      # A deterministic git-level failure on THIS path (e.g. a gitlink/submodule
      # that reached here despite GitMirror's own filtering, or any other object
      # `show` genuinely can't read) — skip just this file, don't fail the job.
      # Distinct from :git_timeout/:git_not_found/:invalid_repo, which are
      # repo-level and still propagate as job errors below.
      {:error, {:git, _code, _msg} = reason} ->
        Logger.warning(
          "skipping unreadable file, not staged: path=#{inspect(path)} reason=#{inspect(reason)}"
        )

        :skip

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp repo_slug(source), do: Source.mirror_slug(source)

  # `nil` is code no grammar covers here (C, shell, CSS, …): HeuristicImpl's.
  defp lang_for(path) do
    name = Path.basename(path)
    ext = name |> Path.extname() |> String.trim_leading(".") |> String.downcase()

    cond do
      # CMake is code, whatever its extension says.
      name == "CMakeLists.txt" -> nil
      lang = @lang_by_ext[ext] -> lang
      true -> lang_for_name(name)
    end
  end

  defp lang_for_name(name) do
    cond do
      # `.gitignore`, `.dockerignore`, …: Path.extname/1 sees no extension.
      String.starts_with?(name, ".") and String.ends_with?(name, "ignore") -> "ignore"
      String.starts_with?(name, "Dockerfile.") -> "dockerfile"
      true -> @lang_by_name[String.upcase(name)]
    end
  end

  defp sha256(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
end
