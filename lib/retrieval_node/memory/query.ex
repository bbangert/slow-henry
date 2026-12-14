defmodule RetrievalNode.Memory.Query do
  @moduledoc """
  Recall over `memories`: ranked id lists fused by reciprocal rank
  (score = sum of 1 / (60 + rank), rank from 1, ties to the higher id): a
  keyword list and, when the query embeds in time, a vector list.

  The query is embedded in a task under `RetrievalNode.MemoryTaskSupervisor`
  (unlinked, so neither a crash nor a deadline kill can take the caller down)
  while the keyword list runs; the deadline counts from the task's launch. `Embedding.Unavailable`, `Embedding.Rejected`, a
  missed deadline (`:memory_recall_embed_timeout_ms`, default 1000) or a crashed
  task all degrade to keyword-only with one warning log; a crash is also
  reported by the task itself.
  """
  import Ecto.Query

  require Logger

  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.{Rejected, Unavailable}
  alias RetrievalNode.Memory.Entry
  alias RetrievalNode.Repo

  @rrf_k 60

  @doc "Best `k` memories for `query`, as maps, best first."
  @spec search(String.t(), String.t() | nil, pos_integer()) :: [map()]
  def search(query, scope, k) do
    pool = max(10 * k, 200)
    timeout = Application.get_env(:retrieval_node, :memory_recall_embed_timeout_ms, 1000)
    deadline = System.monotonic_time(:millisecond) + timeout
    embed = start_embed(query)
    keyword = keyword_ids(query, scope, pool)

    vector =
      case await_embedding(embed, deadline, timeout) do
        nil -> []
        embedding -> vector_ids(embedding, scope, pool)
      end

    fused = fuse([keyword, vector], k)
    rows = fused |> Enum.map(&elem(&1, 0)) |> fetch_rows()

    for {id, score} <- fused, row = Map.get(rows, id), do: Map.put(row, :score, score)
  end

  @doc """
  Fuses ranked id lists (best first) into the top `k` `{id, score}` pairs,
  best first.
  """
  @spec fuse([[integer()]], pos_integer()) :: [{integer(), float()}]
  def fuse(lists, k) do
    lists
    |> Enum.flat_map(fn ids -> ids |> Enum.with_index(1) |> Enum.map(&rank_score/1) end)
    |> Enum.reduce(%{}, fn {id, score}, acc -> Map.update(acc, id, score, &(&1 + score)) end)
    |> Enum.sort_by(fn {id, score} -> {score, id} end, :desc)
    |> Enum.take(k)
  end

  defp rank_score({id, rank}), do: {id, 1 / (@rrf_k + rank)}

  defp keyword_ids(query, scope, pool) do
    base =
      from e in Entry,
        where:
          is_nil(e.superseded_by) and e.kind != "tombstone" and
            fragment("? @@ websearch_to_tsquery('english', ?)", e.tsv, ^query),
        order_by: [
          desc: fragment("ts_rank_cd(?, websearch_to_tsquery('english', ?))", e.tsv, ^query),
          desc: e.id
        ],
        limit: ^pool,
        select: e.id

    base |> scoped(scope) |> Repo.all()
  end

  defp start_embed(query) do
    Task.Supervisor.async_nolink(RetrievalNode.MemoryTaskSupervisor, fn ->
      try do
        {:ok, Embedding.embed(query)}
      rescue
        error in [Unavailable, Rejected] -> {:error, Exception.message(error)}
      end
    end)
  end

  # The budget runs from the task's launch, so time the keyword query took is
  # not added on top of it.
  @doc false
  def await_embedding(task, deadline, timeout) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, embedding}} -> embedding
      {:ok, {:error, message}} -> keyword_only(message)
      {:exit, reason} -> keyword_only("embed task exited: #{inspect(reason)}")
      nil -> keyword_only("no embedding within #{timeout}ms")
    end
  end

  defp keyword_only(reason) do
    Logger.warning("memory recall is keyword-only: #{reason}")
    nil
  end

  # strict_order keeps the scan going until `pool` filtered rows are found while
  # preserving exact distance order (`HybridQuery` measured relaxed_order
  # reordering results).
  defp vector_ids(embedding, scope, pool) do
    vector = Pgvector.new(embedding)

    query =
      from e in Entry,
        where: is_nil(e.superseded_by) and e.kind != "tombstone" and not is_nil(e.embedding),
        order_by: [
          asc: fragment("? <=> ?", e.embedding, type(^vector, Pgvector.Ecto.Vector)),
          desc: e.id
        ],
        limit: ^pool,
        select: e.id

    {:ok, ids} =
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT set_config('hnsw.ef_search', $1, true), set_config('hnsw.iterative_scan', 'strict_order', true)",
          [Integer.to_string(pool)]
        )

        query |> scoped(scope) |> Repo.all()
      end)

    ids
  end

  defp scoped(query, nil), do: query
  defp scoped(query, scope), do: where(query, [e], e.scope == ^scope)

  defp fetch_rows(ids) do
    from(e in Entry,
      where: e.id in ^ids,
      select: %{
        id: e.id,
        kind: e.kind,
        scope: e.scope,
        text: e.text,
        created_at: e.created_at,
        source_task: e.source_task,
        board: e.board
      }
    )
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end
end
