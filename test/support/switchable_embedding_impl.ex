defmodule RetrievalNode.Embedding.SwitchableImpl do
  @moduledoc """
  Test-only `Embedding` impl that behaves like `StubImpl` until
  `Application.put_env(:retrieval_node, :embedding_outage, true)`, then raises
  `Embedding.Unavailable` like an unreachable llama-server would. Config is
  global, so tests using it must be `async: false`. `:embedding_outage` may also
  be `{:after, n}`: the next `n` embed calls succeed, then the outage starts.
  If `:embedding_probe` is a pid, every embed call sends it `:embed_attempt`
  first. `:embedding_delay_ms` sleeps that long before every call.
  """
  @behaviour RetrievalNode.Embedding

  alias RetrievalNode.Embedding.{StubImpl, Unavailable}

  @impl true
  def dimensions, do: StubImpl.dimensions()

  @impl true
  def profile, do: StubImpl.profile()

  @impl true
  def embed(text) do
    check!()
    StubImpl.embed(text)
  end

  @impl true
  def embed_batch(texts) do
    check!()
    StubImpl.embed_batch(texts)
  end

  defp check! do
    with pid when is_pid(pid) <- Application.get_env(:retrieval_node, :embedding_probe),
         do: send(pid, :embed_attempt)

    if ms = Application.get_env(:retrieval_node, :embedding_delay_ms), do: Process.sleep(ms)

    case Application.get_env(:retrieval_node, :embedding_outage, false) do
      false ->
        :ok

      {:after, n} when n > 0 ->
        Application.put_env(:retrieval_node, :embedding_outage, {:after, n - 1})

      _down ->
        raise Unavailable, reason: :econnrefused, message: "test outage"
    end
  end
end
