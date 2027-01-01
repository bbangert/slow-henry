defmodule RetrievalNode.Search.RerankUnavailableTest do
  # async: false — swaps the configured reranking impl.
  use RetrievalNode.DataCase, async: false

  alias RetrievalNode.Embedding.StubImpl
  alias RetrievalNode.Repo
  alias RetrievalNode.Reranking
  alias RetrievalNode.Reranking.{NxServingImpl, Serving}
  alias RetrievalNode.Retrieval.{Chunk, Source}
  alias RetrievalNode.Search

  setup do
    prev = Application.get_env(:retrieval_node, :reranking_impl)
    on_exit(fn -> Application.put_env(:retrieval_node, :reranking_impl, prev) end)

    source = Repo.insert!(%Source{source_type: :git_repo, name: "app", identifier: "acme/app"})

    for n <- 1..3 do
      Repo.insert!(%Chunk{
        source_id: source.id,
        source_type: :git_repo,
        chunk_key: "k#{n}",
        content_hash: "h#{n}",
        content: "widget number #{n}",
        context_breadcrumb: "a.ex",
        embedding: Pgvector.new(StubImpl.embed("widget number #{n}"))
      })
    end

    :ok
  end

  test "an impl without available?/0 is always available" do
    assert Reranking.available?()
  end

  test "the in-process impl is available only while its serving runs" do
    Application.put_env(:retrieval_node, :reranking_impl, NxServingImpl)
    refute Reranking.available?()

    Process.register(self(), Serving.name())
    assert Reranking.available?()
    Process.unregister(Serving.name())
  end

  test "a rerank asked for with no reranker keeps the RRF ranking" do
    Application.put_env(:retrieval_node, :reranking_impl, NxServingImpl)

    hits = Search.hybrid_search("widget", rerank: true, top_k: 2)

    assert hits == Search.hybrid_search("widget", rerank: false, top_k: 2)
    assert length(hits) == 2
    refute Enum.any?(hits, &Map.has_key?(&1, :fused_score))
  end
end
