defmodule RetrievalNode.Ingest.Workers.ReleaseSync do
  @moduledoc """
  Indexes the published releases of a git source on github.com that has
  `releases = true` in sources.toml, pre-releases included, each as one document
  (`Ingest.Releases` renders it). `Ingest.GitHubSync` describes what it has in common
  with the other syncs. The source's `max_age` (`MaxAge`) leaves out what was published
  before.

  GitHub can't list releases by their last update, so there is no watermark: each run
  lists them all, stages those whose `revision` is not the one indexed, and removes what
  is no longer listed. What is staged counts as indexed. A run stops after 240 documents
  and the next one continues: they go by id, the highest first, and the cursor has the
  last one done, of a `pass` or of a `rechunk`, which stages every one. What is new or
  changes behind it waits for the next pass.

  A release that fails by itself, as when the mirror is damaged, is logged and left as it
  is indexed. The job fails once the others are done, so the next tries have only that
  one to do. One that a re-chunk left is in the cursor, under `force`, until it is done.

  One published since `RepoSync` last fetched is indexed without its changes, and again
  once the mirror has its commit. Without a mirror, the job fails and is tried again. One
  that the scrubber refuses leaves nothing behind, so it is read again by every pass.
  """
  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    # See RepoSync. The source's other syncs may run at the same time.
    unique: [
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias RetrievalNode.Ingest.{GitHubDocs, GitHubSync, GitMirror, MaxAge, Releases, SyncCursor}
  alias RetrievalNode.Retrieval.Source

  @key "releases"
  @kind "releases"
  # Releases looked at together, and how many times a run may stage some.
  @batch 8
  @max_batches 30

  @doc "See `GitHubSync.due/2`."
  @spec due(Ecto.Queryable.t()) :: Ecto.Query.t()
  def due(query), do: GitHubSync.due(query, @key)

  @doc "See `GitHubSync.now/2`."
  @spec now(Ecto.UUID.t()) :: Oban.Job.changeset()
  def now(source_id), do: GitHubSync.now(__MODULE__, source_id)

  @impl Oban.Worker
  def timeout(_job), do: GitHubSync.timeout()

  @impl Oban.Worker
  def backoff(job), do: GitHubSync.backoff(job)

  @impl Oban.Worker
  def perform(job), do: GitHubSync.perform(job, @key, @kind, &sync/2)

  defp sync(source, repo) do
    with :ok <- GitMirror.mirrored(Source.mirror_slug(source)),
         {:ok, releases} <- Releases.list(repo) do
      cutoff = MaxAge.cutoff(source.config)
      inside = Enum.filter(releases, &(&1.published_at >= cutoff))
      cursor = source.id |> SyncCursor.get(@key) |> listed_only(inside)
      indexed = GitHubDocs.revisions(source, @kind)
      gone = Map.keys(indexed) -- Enum.map(inside, &path/1)
      GitHubDocs.remove!(source, @key, gone, cursor)

      inside
      |> to_do(indexed, cursor)
      |> Enum.chunk_every(@batch)
      |> stage(
        %{
          source: source,
          repo: repo,
          releases: releases,
          indexed: indexed,
          failure: cursor[position(cursor)]["failed"] && {:error, :releases_skipped}
        },
        cursor,
        1
      )
    end
  end

  defp listed_only(%{"force" => forced} = cursor, releases) do
    listed = MapSet.new(releases, & &1.id)
    %{cursor | "force" => Enum.filter(forced, &(&1 in listed))}
  end

  defp listed_only(cursor, _releases), do: cursor || %{}

  defp path(release), do: GitHubDocs.path(@kind, release.id)

  # Most are as they were, which takes no look at the mirror.
  defp to_do(releases, indexed, cursor) do
    last = cursor[position(cursor)]["after"]

    releases
    |> Enum.reject(
      &(indexed[path(&1)] == Releases.revision(&1, :known) and not force?(cursor, &1.id))
    )
    |> Enum.filter(&(last == nil or &1.id < last))
    |> Enum.sort_by(& &1.id, :desc)
  end

  defp force?(cursor, id), do: is_map_key(cursor, "rechunk") or id in (cursor["force"] || [])

  # Those of a batch that were to be forced, and aren't `done`, still are.
  defp keep_forced(cursor, releases, done) do
    ids = Enum.map(releases, & &1.id)
    left = Enum.filter(ids, &(force?(cursor, &1) and &1 not in done))

    case ((cursor["force"] || []) -- ids) ++ left do
      [] -> Map.delete(cursor, "force")
      forced -> Map.put(cursor, "force", forced)
    end
  end

  # The run that ends the pass fails for what was skipped by those before it.
  defp done(release, nil), do: %{"after" => release.id}
  defp done(release, _failure), do: %{"after" => release.id, "failed" => true}

  defp position(%{"rechunk" => _}), do: "rechunk"
  defp position(_cursor), do: "pass"

  defp stage([], sync, cursor, _batch) do
    cursor = cursor |> Map.drop(["rechunk", "pass"]) |> keep_forced([], [])
    SyncCursor.put!(sync.source.id, %{@key => cursor})
    sync.failure || :ok
  end

  defp stage(_batches, _sync, _cursor, batch) when batch > @max_batches, do: {:snooze, 1}

  defp stage([releases | batches], sync, cursor, batch) do
    {known, sync} = changes(releases, sync)

    changed =
      Enum.filter(known, fn {release, changes} ->
        force?(cursor, release.id) or
          sync.indexed[path(release)] != Releases.revision(release, changes)
      end)

    case read(sync.repo, changed) do
      {:ok, documents} ->
        read = MapSet.new(documents, & &1.id)
        missing = for {r, _changes} <- changed, r.id not in read, do: r
        sync = Enum.reduce(missing, sync, &failed(&2, &1, {:error, :item_missing}))
        rows = for d <- documents, do: row(sync.source, d, force?(cursor, d.id))

        cursor =
          cursor
          |> keep_forced(releases, read)
          |> Map.put(position(cursor), done(List.last(releases), sync.failure))

        GitHubDocs.stage!(sync.source, @key, rows, cursor)
        stage(batches, sync, cursor, if(documents == [], do: batch, else: batch + 1))

      # GitHub doesn't answer. The next pass begins with what is published since.
      failure ->
        SyncCursor.put!(sync.source.id, %{@key => Map.delete(cursor, "pass")})
        failure
    end
  end

  # Compared with all releases, also those too old to be indexed.
  defp changes(releases, sync) do
    slug = Source.mirror_slug(sync.source)

    Enum.flat_map_reduce(releases, sync, fn release, sync ->
      case Releases.changes(slug, release, sync.releases) do
        {:ok, changes} -> {[{release, changes}], sync}
        failure -> {[], failed(sync, release, failure)}
      end
    end)
  end

  # It stays as it is indexed, and doesn't keep the others out.
  defp failed(sync, release, {:error, reason} = failure) do
    Logger.warning("source=#{sync.source.name} release #{release.id} skipped: #{inspect(reason)}")
    %{sync | failure: failure}
  end

  defp read(_repo, []), do: {:ok, []}
  defp read(repo, releases), do: Releases.read(repo, releases)

  defp row(source, document, force?) do
    row = GitHubDocs.row(source, @kind, document.id, document.text, document.metadata)
    if force?, do: Map.put(row, :force, true), else: row
  end
end
