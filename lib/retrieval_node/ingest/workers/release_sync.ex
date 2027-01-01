defmodule RetrievalNode.Ingest.Workers.ReleaseSync do
  @moduledoc """
  Indexes the published releases of a git source on github.com that has
  `releases = true` in sources.toml, pre-releases included, each as one document
  (`Ingest.Releases` renders it). `Ingest.GitHubSync` describes what it has in common
  with the other syncs. The source's `max_age` (`MaxAge`) leaves out what was published
  before.

  GitHub can't list releases by their last update, so there is no watermark: each run
  lists them all, stages those whose `revision` is not the one indexed, and removes what
  is no longer listed. What is staged counts as indexed, so a run that stops after
  240 documents continues by starting again. Only a re-chunk, which stages every
  one, keeps its position in the cursor: they go by id, and it is the last one done.

  One published since `RepoSync` last fetched is indexed without its changes, and again
  once the mirror has its commit. Without a mirror, the job fails and is tried again. One
  that the scrubber refuses leaves nothing behind, so it is read again by every run.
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
    with {:ok, _sha} <- GitMirror.head_sha(Source.mirror_slug(source)),
         {:ok, releases} <- Releases.list(repo) do
      cutoff = MaxAge.cutoff(source.config)
      inside = Enum.filter(releases, &(&1.published_at >= cutoff))
      cursor = SyncCursor.get(source.id, @key) || %{}
      indexed = GitHubDocs.revisions(source, @kind)
      gone = Map.keys(indexed) -- Enum.map(inside, &path/1)
      GitHubDocs.remove!(source, @key, gone, cursor)

      inside
      |> to_do(indexed, cursor)
      |> Enum.chunk_every(@batch)
      |> stage(%{source: source, repo: repo, releases: releases, indexed: indexed}, cursor, 1)
    end
  end

  defp path(release), do: GitHubDocs.path(@kind, release.id)

  defp to_do(releases, _indexed, %{"rechunk" => %{"after" => done}}),
    do: releases |> Enum.filter(&(&1.id > (done || 0))) |> Enum.sort_by(& &1.id)

  # Most are as they were, which takes no look at the mirror.
  defp to_do(releases, indexed, _cursor),
    do: Enum.reject(releases, &(indexed[path(&1)] == Releases.revision(&1, :known)))

  defp stage([], %{source: source}, cursor, _batch) do
    SyncCursor.put!(source.id, %{@key => Map.delete(cursor, "rechunk")})
  end

  defp stage(_batches, _sync, _cursor, batch) when batch > @max_batches, do: {:snooze, 1}

  defp stage([releases | batches], sync, cursor, batch) do
    with {:ok, rows} <- rows(releases, sync, is_map_key(cursor, "rechunk")) do
      cursor = done(cursor, List.last(releases).id)
      GitHubDocs.stage!(sync.source, @key, rows, cursor)
      stage(batches, sync, cursor, if(rows == [], do: batch, else: batch + 1))
    end
  end

  defp done(%{"rechunk" => _} = cursor, id), do: %{cursor | "rechunk" => %{"after" => id}}
  defp done(cursor, _id), do: cursor

  defp rows(releases, sync, force?) do
    with {:ok, known} <- changes(releases, sync),
         changed =
           Enum.filter(known, fn {release, changes} ->
             force? or sync.indexed[path(release)] != Releases.revision(release, changes)
           end),
         {:ok, documents} <- read(sync.repo, changed) do
      rows = for d <- documents, do: GitHubDocs.row(sync.source, @kind, d.id, d.text, d.metadata)
      {:ok, if(force?, do: Enum.map(rows, &Map.put(&1, :force, true)), else: rows)}
    end
  end

  # Compared with all releases, also those too old to be indexed.
  defp changes(releases, sync) do
    slug = Source.mirror_slug(sync.source)

    Enum.reduce_while(Enum.reverse(releases), {:ok, []}, fn release, {:ok, done} ->
      case Releases.changes(slug, release, sync.releases) do
        {:ok, changes} -> {:cont, {:ok, [{release, changes} | done]}}
        error -> {:halt, error}
      end
    end)
  end

  defp read(_repo, []), do: {:ok, []}
  defp read(repo, releases), do: Releases.read(repo, releases)
end
