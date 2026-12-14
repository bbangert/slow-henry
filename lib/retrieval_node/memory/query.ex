defmodule RetrievalNode.Memory.Query do
  @moduledoc """
  Recall over `memories`: ranked id lists fused by reciprocal rank
  (score = sum of 1 / (60 + rank), rank from 1, ties to the higher id). Only the
  keyword list exists so far; a vector list is one more entry in the list
  handed to `fuse/2`.
  """
  import Ecto.Query

  alias RetrievalNode.Memory.Entry
  alias RetrievalNode.Repo

  @rrf_k 60

  @doc "Best `k` memories for `query`, as maps, best first."
  @spec search(String.t(), String.t() | nil, pos_integer()) :: [map()]
  def search(query, scope, k) do
    pool = max(10 * k, 200)
    fused = fuse([keyword_ids(query, scope, pool)], k)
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
