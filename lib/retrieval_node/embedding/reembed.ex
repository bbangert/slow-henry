defmodule RetrievalNode.Embedding.Reembed do
  @moduledoc """
  Bulk re-embedding: brings every chunk whose vector is not in the configured
  profile's space (`Embedding.profile/0`) into it. Needed after switching to an
  impl with another profile; without it `FileIngest` only converts the files
  that happen to change.

  Nothing here writes `chunks` outside the source's `Ingest.SourceOwner`.
  `request/1` queues a job (`Ingest.Workers.ReembedSync`), which runs on the
  node that runs ingest, so "the configured profile" is that node's. The job
  calls `hand_over/1` for each source with stale chunks:

    * a syncable git source gets a full `RepoSync`: every file is re-staged and
      `FileIngest` re-embeds the stale chunks from exactly the input ingest uses.
      Its pull requests, issues and releases, which are no files, get a
      re-chunking `PullRequestSync`, `IssueSync` and `ReleaseSync`;
    * any other source (Jira, Drive, inactive or denied git) has no content to
      re-stage, so it gets one `"reembed"` row in its `pending_chunks` mailbox,
      and its owner re-embeds the stored chunks a batch at a time (`apply/1`).
      Such a source may have no sync to wake its owner, so the row gets a job
      of its own that does, until the row is finished (`wake/1`).

  Both carry on after a restart or an embedding outage, and only stale chunks
  are redone. Not everything converges by itself: a full `RepoSync` that fails
  for good is not retried, and in a syncable git source a chunk whose file
  ingest rejects or skips (an input the backend refuses, a file over the size
  limit) stays stale. `--status` shows what is left; a new request tries again.
  """

  import Ecto.Query

  require Logger

  alias RetrievalNode.Chunking.EmbedText
  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.Rejected
  alias RetrievalNode.Ingest
  alias RetrievalNode.Ingest.{PendingChunks, SourceOwner}
  alias RetrievalNode.Ingest.Workers.{IssueSync, PullRequestSync, ReembedSync, ReleaseSync}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @batch_size 64
  # Scans of the whole chunks table, for jobs and admin commands only.
  @scan_timeout :timer.minutes(10)
  # How long to wait for a running sync before asking it for a full one again.
  @busy_snooze_s 60
  # How often a reembed row's owner is woken.
  @wake_s 60

  @doc """
  Queues the re-embed of every source with stale chunks, or only of the
  source(s) named `source_name`. Returns as soon as the job is queued.
  """
  @spec request(String.t() | nil) ::
          {:ok, :queued | :already_queued} | {:error, :unknown_source | term()}
  def request(source_name \\ nil) do
    if source_name && not Repo.exists?(where(Source, name: ^source_name)) do
      {:error, :unknown_source}
    else
      case Oban.insert(ReembedSync.new(%{"source_name" => source_name})) do
        {:ok, %Oban.Job{conflict?: true}} -> {:ok, :already_queued}
        {:ok, _job} -> {:ok, :queued}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  `request/1` for an operator command: the message to print, or a raise so the
  command exits with a failure when nothing was queued.
  """
  @spec request!(String.t() | nil) :: String.t()
  def request!(source_name \\ nil) do
    case request(source_name) do
      {:ok, :queued} ->
        "Queued. The node running ingest does the work; watch it with the status command."

      {:ok, :already_queued} ->
        "A re-embed request like this is already queued."

      {:error, :unknown_source} ->
        raise ArgumentError, "no source is named #{inspect(source_name)}"

      {:error, reason} ->
        raise "could not queue the re-embed: #{inspect(reason)}"
    end
  end

  @doc "Ids of the sources (all, or those named `source_name`) with stale chunks."
  @spec stale_source_ids(String.t() | nil) :: [Ecto.UUID.t()]
  def stale_source_ids(source_name \\ nil) do
    Chunk
    |> Chunk.stale(Embedding.profile())
    |> named(source_name)
    |> distinct(true)
    |> select([c], c.source_id)
    |> Repo.all(timeout: @scan_timeout)
  end

  defp named(query, nil), do: query

  defp named(query, name) do
    ids = from(s in Source, where: s.name == ^name, select: s.id)
    where(query, [c], c.source_id in subquery(ids))
  end

  @doc """
  Hands one source's stale chunks to whatever can re-embed them (see the
  moduledoc). The result is an Oban `perform/1` return value.
  """
  @spec hand_over(Ecto.UUID.t()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def hand_over(source_id) do
    profile = Embedding.profile()
    stale = Chunk |> where(source_id: ^source_id) |> Chunk.stale(profile)

    case Repo.get(Source, source_id) do
      nil ->
        :ok

      source ->
        cond do
          not Repo.exists?(stale, timeout: @scan_timeout) -> :ok
          source.source_type == :git_repo and Source.syncable?(source) -> full_resync(source)
          true -> stage(source, profile)
        end
    end
  end

  # Queues all its syncs or, while one of them is running, none: each starts over
  # every time this asks for it.
  defp full_resync(source) do
    Repo.transaction(fn ->
      with {:ok, %{busy: []}} <- Ingest.force_full_resync_git_source(source),
           {:ok, %{busy: []}} <- rechunk(source, PullRequestSync),
           {:ok, %{busy: []}} <- rechunk(source, IssueSync),
           {:ok, %{busy: []}} <- rechunk(source, ReleaseSync) do
        :ok
      else
        {:ok, _busy} -> Repo.rollback(:busy)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, :busy} -> {:snooze, @busy_snooze_s}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rechunk(source, worker) do
    due = Source |> where(id: ^source.id) |> worker.due() |> Repo.all()
    Ingest.enqueue_resync(due, worker, %{"rechunk" => true})
  end

  # The row and the job that wakes its owner commit together, so there is never
  # one without the other. Each row has its own job: one that is just finishing
  # for an older row can't stand in for this one.
  defp stage(source, profile) do
    {:ok, _job} =
      Repo.transaction(fn ->
        row = PendingChunks.insert_reembed(source, profile)
        # The job lives as long as the row, so a few unrelated database errors
        # over that time must not discard it.
        {:ok, job} = Oban.insert(ReembedSync.new(%{"row_id" => row.id}, max_attempts: 20))
        job
      end)

    :ok
  end

  @doc """
  Wakes the owner of a `"reembed"` row, and asks to be run again while the row
  is unfinished. `SourceOwner.notify/1` is only a hint: it can reach an owner
  that is stopping, and nothing else starts one for a row that is backing off.
  Like a sync's notify, it is not bounded by the resume concurrency limit.
  The result is an Oban `perform/1` return value.
  """
  @spec wake(integer()) :: :ok | {:snooze, pos_integer()}
  def wake(row_id) do
    case PendingChunks.reembed_row(row_id) do
      nil -> :ok
      row -> wake_owner(row, row.attempts >= SourceOwner.max_file_attempts())
    end
  end

  defp wake_owner(row, false = _out_of_attempts) do
    SourceOwner.notify(row.source_id)
    {:snooze, @wake_s}
  end

  # An attempt is counted before it runs, so the last one may still be running:
  # the row is only given up on for certain once no owner is left.
  defp wake_owner(row, true) do
    if SourceOwner.whereis(row.source_id), do: {:snooze, @wake_s}, else: :ok
  end

  @doc """
  One batch of a `"reembed"` mailbox row: re-embeds the source's next stale
  chunks, then moves the row's cursor past them, or deletes the row after the
  last batch. A cursor made under another profile is ignored. Called only by the source's `SourceOwner`, which is what makes it
  safe to write back by id.

  A chunk the backend rejects stays stale and is skipped. Any other failure
  raises and leaves the cursor where it was.
  """
  @spec apply(PendingChunk.t()) ::
          {:ok, %{action: :reembedded, embedded: non_neg_integer()}}
  def apply(%PendingChunk{status: "reembed"} = row) do
    profile = Embedding.profile()
    size = Application.get_env(:retrieval_node, :reembed_batch_size, @batch_size)

    chunks =
      Chunk
      |> where(source_id: ^row.source_id)
      |> Chunk.stale(profile)
      |> past(cursor(row, profile))
      # By chunk_key, which the (source_id, chunk_key) index serves directly.
      |> order_by([c], c.chunk_key)
      |> limit(^size)
      |> select([c], struct(c, [:id, :chunk_key, :context_breadcrumb, :content, :metadata]))
      |> Repo.all()

    embedded = embed(chunks)

    {:ok, :ok} =
      Repo.transaction(fn ->
        Enum.each(embedded, &store(&1, profile))

        if length(chunks) < size,
          do: PendingChunks.delete_by_ids([row.id]),
          else: PendingChunks.advance_reembed(row, List.last(chunks).chunk_key, profile)

        :ok
      end)

    {:ok, %{action: :reembedded, embedded: length(embedded)}}
  end

  # The row's content_hash is the profile its cursor was made under. After a
  # switch, the chunks behind it are stale again.
  defp cursor(%{content_hash: profile, metadata: metadata}, profile), do: metadata["after"]
  defp cursor(_row, _profile), do: nil

  defp past(query, nil), do: query
  defp past(query, key), do: where(query, [c], c.chunk_key > ^key)

  # The embedder input is rebuilt from the stored breadcrumb and content. That
  # is exact for every chunk except top-level tree-sitter code, whose "defines:"
  # header and import stripping need the file's syntax tree. Those only come
  # through here for a git source that can't sync. Their embed_hash records what
  # was embedded, so an ingest that reads the file again (it changed, or a full
  # resync) embeds them properly; an incremental sync leaves unchanged files be.
  defp embed([]), do: []

  defp embed(chunks) do
    entries = Enum.map(chunks, &{&1, EmbedText.legacy_text(&1.context_breadcrumb, &1.content)})

    try do
      embed_entries(entries)
    rescue
      # One bad input fails a whole batch: find it, and keep the others.
      Rejected -> Enum.flat_map(entries, &embed_one/1)
    end
  end

  defp embed_entries(entries) do
    vectors = entries |> Enum.map(&elem(&1, 1)) |> Embedding.embed_batch()

    if length(vectors) != length(entries) do
      raise "embed_batch returned #{length(vectors)} vectors for #{length(entries)} chunk(s)"
    end

    Enum.zip_with(entries, vectors, fn {chunk, text}, vector -> {chunk, text, vector} end)
  end

  defp embed_one({chunk, _text} = entry) do
    embed_entries([entry])
  rescue
    error in Rejected ->
      Logger.warning("re-embed skipped chunk_id=#{chunk.id}: #{Exception.message(error)}")
      []
  end

  defp store({chunk, text, vector}, profile) do
    embed_hash = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

    Chunk
    |> where(id: ^chunk.id)
    |> Repo.update_all(
      set: [
        embedding: Pgvector.new(vector),
        embedding_profile: profile,
        metadata: Map.put(chunk.metadata, "embed_hash", embed_hash),
        updated_at: DateTime.utc_now()
      ]
    )
  end

  @doc "How many chunks there are, and how many of them still need re-embedding."
  @spec coverage() :: %{total: non_neg_integer(), stale: non_neg_integer()}
  def coverage do
    stale = Chunk.stale?(Embedding.profile())

    Chunk
    |> select(
      ^%{total: dynamic([c], count(c.id)), stale: dynamic([c], filter(count(c.id), ^stale))}
    )
    |> Repo.one(timeout: :timer.seconds(60))
  end

  @doc """
  Progress report for `mix rn.reembed --status`: chunk counts per profile and
  mailbox rows per status.
  """
  @spec status_report() :: String.t()
  def status_report do
    by_profile =
      Chunk
      |> group_by([c], c.embedding_profile)
      |> select([c], {c.embedding_profile, count(c.id)})
      |> Repo.all(timeout: @scan_timeout)
      |> Enum.reduce(%{}, fn {profile, count}, acc ->
        Map.update(acc, profile || Embedding.baseline_profile(), count, &(&1 + count))
      end)

    mailbox =
      PendingChunk
      |> group_by([p], p.status)
      |> select([p], {p.status, count(p.id)})
      |> Repo.all()

    """
    Configured in this VM: #{Embedding.profile()}
    Chunks by profile:
    #{lines(by_profile)}
    pending_chunks by status:
    #{lines(mailbox)}
    Gave up after max attempts: #{PendingChunks.failed_count()}
    """
  end

  defp lines(counts) do
    case Enum.sort(counts) do
      [] -> "  (none)"
      counts -> Enum.map_join(counts, "\n", fn {name, count} -> "  #{name}: #{count}" end)
    end
  end
end
