defmodule RetrievalNode.Embedding.StubImpl do
  @moduledoc """
  Deterministic, model-free embedding implementation for tests. Lets the ingest
  pipeline (`Ingest.FileIngest`) and any embedding-dependent code run without
  loading nomic-embed-text or EXLA. Vectors are a stable function of the input
  text (so a test can assert two identical texts embed identically) and
  384-dim to match the real impl. `:stub_embedding_profile` overrides the
  profile it reports, to simulate a switch of vector space, and a batch holding
  a text that contains `:stub_embedding_reject` raises `Embedding.Rejected`.
  """
  @behaviour RetrievalNode.Embedding

  @dimensions 384

  @impl true
  def dimensions, do: @dimensions

  @impl true
  def profile do
    Application.get_env(
      :retrieval_node,
      :stub_embedding_profile,
      RetrievalNode.Embedding.baseline_profile()
    )
  end

  @impl true
  def embed(text) when is_binary(text) do
    for i <- 1..@dimensions, do: :math.sin(:erlang.phash2({text, i}) / 1_000_000)
  end

  @impl true
  def embed_batch(texts) when is_list(texts) do
    reject = Application.get_env(:retrieval_node, :stub_embedding_reject)

    if reject && Enum.any?(texts, &String.contains?(&1, reject)),
      do: raise(RetrievalNode.Embedding.Rejected, reason: :test_reject)

    Enum.map(texts, &embed/1)
  end
end
