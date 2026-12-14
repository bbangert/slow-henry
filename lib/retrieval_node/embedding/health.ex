defmodule RetrievalNode.Embedding.Health do
  @moduledoc """
  Cached readiness probe for the external embedding sidecar, used by `/healthz`.

  The result is kept in `:persistent_term` for `:probe_ttl_ms` (default 10 s) so
  health polling doesn't hammer llama-server. No process is needed: a concurrent
  expiry may run the probe twice, which is harmless. `persistent_term` updates
  are rare (at most once per TTL) so its global-GC cost on write is negligible.
  """

  alias RetrievalNode.Embedding.LlamaCppSidecarImpl

  @key {__MODULE__, :probe}
  @default_ttl_ms 10_000
  @probe_timeout_ms 2_000

  @doc "`:ok` or `{:error, reason}`, cached for the configured TTL."
  @spec check() :: :ok | {:error, String.t()}
  def check do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@key, nil) do
      {expires_at, result} when expires_at > now ->
        result

      _ ->
        result = LlamaCppSidecarImpl.probe(@probe_timeout_ms)
        :persistent_term.put(@key, {now + ttl_ms(), result})
        result
    end
  end

  @doc "Drops the cached result."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@key)
    :ok
  end

  defp ttl_ms, do: Application.get_env(:retrieval_node, :embedding_probe_ttl_ms, @default_ttl_ms)
end
