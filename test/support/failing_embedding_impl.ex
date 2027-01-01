defmodule RetrievalNode.Embedding.FailingImpl do
  @moduledoc """
  Test-only `Embedding` impl that always fails: `Embedding.Rejected` when
  `:embedding_failure` is `:rejected`, otherwise a plain `RuntimeError`.
  """
  @behaviour RetrievalNode.Embedding

  alias RetrievalNode.Embedding.Rejected

  @impl true
  def dimensions, do: 384

  @impl true
  def profile, do: RetrievalNode.Embedding.baseline_profile()

  @impl true
  def embed(_text) do
    case Application.get_env(:retrieval_node, :embedding_failure) do
      :rejected -> raise Rejected, reason: :too_long
      _ -> raise "embedding exploded"
    end
  end

  @impl true
  def embed_batch(texts), do: Enum.map(texts, &embed/1)
end
