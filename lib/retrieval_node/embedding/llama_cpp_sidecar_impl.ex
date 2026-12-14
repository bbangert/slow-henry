defmodule RetrievalNode.Embedding.LlamaCppSidecarImpl do
  @moduledoc """
  Embedding implementation that talks HTTP to an external `llama-server`
  (llama.cpp) running with `--embedding` over nomic-embed-text-v1.5, typically
  on a GPU (see `bin/embed-server`).

  Selected at runtime by `EMBEDDING_ENDPOINT` (config/runtime.exs). The server
  returns the full 768-dim mean-pooled vector; this module applies the same
  Matryoshka step as `RetrievalNode.Embedding.NxServingImpl` — keep the leading
  384 dims, L2-renormalise — so stored vectors are interchangeable.

  ## Truncation

  llama-server fails a whole request when any single input exceeds the per-slot
  context. The in-process serving truncates at 512 tokens, so this client does
  too (`:token_limit`) to keep vectors comparable. A WordPiece token consumes at
  least one byte, so a text of `byte_size <= limit - 2` can never overflow and
  is sent as a string without a tokenize call. Longer texts are tokenized via
  `/tokenize`; if over the limit they are replaced by a token array holding the
  first `limit - 1` tokens plus the final (SEP) token. The server accepts string
  and token-array inputs mixed in one request.

  The server's per-slot context (`-c` / `-np`) must be `>= :token_limit`.

  ## Configuration (read at call time)

      config :retrieval_node, RetrievalNode.Embedding.LlamaCppSidecarImpl,
        endpoint: "http://127.0.0.1:8089",
        batch_size: 64,
        token_limit: 512,
        receive_timeout_ms: 60_000,
        req_options: []

  `:req_options` is merged into every `Req` request (the test seam for
  `plug: {Req.Test, ...}`).

  Failures raise `RetrievalNode.Embedding.Unavailable`; nothing is retried or
  fallen back beyond a short transport retry inside `Req`.
  """

  @behaviour RetrievalNode.Embedding

  alias RetrievalNode.Embedding.Unavailable

  @dimensions 384
  @norm_epsilon 1.0e-12
  @tokenize_concurrency 4

  @defaults [
    endpoint: nil,
    batch_size: 64,
    token_limit: 512,
    receive_timeout_ms: 60_000,
    req_options: []
  ]

  @impl true
  def dimensions, do: @dimensions

  @impl true
  def embed(text) when is_binary(text) do
    [vector] = embed_batch([text])
    vector
  end

  @impl true
  def embed_batch([]), do: []

  def embed_batch(texts) when is_list(texts) do
    config = config()

    texts
    |> prepare_inputs(config)
    |> Enum.chunk_every(config.batch_size)
    |> Enum.flat_map(&embed_inputs(&1, config))
  end

  @doc """
  Embeds one short string for readiness checks, with no retries. Returns `:ok`
  or `{:error, reason_string}` within `timeout_ms`; never raises for an
  unavailable server.

  `timeout_ms` is an overall deadline. Req's `:receive_timeout` only bounds the
  wait between response chunks, not connection establishment or pool checkout,
  so the request runs in a task that is killed when the deadline passes.
  """
  @spec probe(pos_integer()) :: :ok | {:error, String.t()}
  def probe(timeout_ms) do
    task = Task.async(fn -> probe_request(timeout_ms) end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, "llama-server did not answer within #{timeout_ms} ms"}
    end
  end

  defp probe_request(timeout_ms) do
    config = %{config() | receive_timeout_ms: timeout_ms, retry: false}
    _ = embed_inputs(["ping"], config)
    :ok
  rescue
    e in Unavailable -> {:error, Exception.message(e)}
  end

  defp config do
    overrides = Application.get_env(:retrieval_node, __MODULE__, [])

    @defaults
    |> Keyword.merge(overrides)
    |> Map.new()
    |> Map.put(:retry, :transient)
    |> require_endpoint!()
  end

  defp require_endpoint!(%{endpoint: endpoint} = config) when endpoint not in [nil, ""],
    do: config

  defp require_endpoint!(_config),
    do:
      raise(Unavailable,
        reason: "no :endpoint configured",
        message: "llama-server not configured"
      )

  # -- Truncation ------------------------------------------------------------

  defp prepare_inputs(texts, config) do
    limit = config.token_limit

    texts
    |> Enum.map(fn text ->
      if byte_size(text) <= limit - 2, do: {:short, text}, else: {:long, text}
    end)
    |> resolve_long(config)
  end

  defp resolve_long(tagged, config) do
    long = for {:long, text} <- tagged, do: text

    resolved =
      long
      |> Task.async_stream(&tokenize(&1, config),
        max_concurrency: @tokenize_concurrency,
        timeout: config.receive_timeout_ms,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.map(&unwrap_tokenized!/1)

    {inputs, []} =
      Enum.map_reduce(tagged, resolved, fn
        {:short, text}, rest -> {text, rest}
        {:long, _text}, [input | rest] -> {input, rest}
      end)

    inputs
  end

  defp unwrap_tokenized!({:ok, {:ok, input}}), do: input

  defp unwrap_tokenized!({:ok, {:error, reason}}),
    do: raise(Unavailable, reason: reason, message: "llama-server /tokenize failed")

  defp unwrap_tokenized!({:exit, reason}),
    do: raise(Unavailable, reason: reason, message: "llama-server /tokenize failed")

  defp tokenize(text, config) do
    limit = config.token_limit

    case post(config, "/tokenize", %{content: text, add_special: true}) do
      {:ok, %{"tokens" => [_ | _] = tokens}} when length(tokens) > limit ->
        {:ok, Enum.take(tokens, limit - 1) ++ [List.last(tokens)]}

      {:ok, %{"tokens" => tokens}} when is_list(tokens) ->
        {:ok, text}

      {:ok, other} ->
        {:error, "malformed /tokenize body: #{inspect(other, limit: 5)}"}

      {:error, _} = error ->
        error
    end
  end

  # -- Embedding -------------------------------------------------------------

  defp embed_inputs(inputs, config) do
    case post(config, "/v1/embeddings", %{input: inputs}) do
      {:ok, body} ->
        parse_embeddings!(body, length(inputs))

      {:error, reason} ->
        raise Unavailable, reason: reason, message: "llama-server request failed"
    end
  end

  defp parse_embeddings!(%{"data" => data}, expected) when is_list(data) do
    if length(data) != expected do
      fail!("expected #{expected} vectors, got #{length(data)}")
    end

    data
    |> Enum.sort_by(&index!/1)
    |> Enum.with_index()
    |> Enum.map(fn {item, position} ->
      if index!(item) != position, do: fail!("embedding indexes are not 0..#{expected - 1}")
      item |> vector!() |> renormalize()
    end)
  end

  defp parse_embeddings!(body, _expected),
    do: fail!("malformed /v1/embeddings body: #{inspect(body, limit: 5)}")

  defp index!(%{"index" => index}) when is_integer(index), do: index
  defp index!(item), do: fail!("embedding item without integer index: #{inspect(item, limit: 3)}")

  defp vector!(%{"embedding" => vec}) when is_list(vec) do
    cond do
      length(vec) < @dimensions -> fail!("vector has #{length(vec)} dims, need >= #{@dimensions}")
      not Enum.all?(vec, &is_number/1) -> fail!("vector contains non-numeric values")
      true -> vec
    end
  end

  defp vector!(item), do: fail!("embedding item without vector: #{inspect(item, limit: 3)}")

  defp fail!(reason), do: raise(Unavailable, reason: reason, message: "bad llama-server response")

  # Matryoshka truncation + L2 renormalisation. The epsilon floor keeps an
  # all-zero vector at zeros instead of NaN.
  defp renormalize(vec) do
    head = Enum.take(vec, @dimensions)
    norm = head |> Enum.reduce(0.0, fn x, acc -> acc + x * x end) |> :math.sqrt()
    norm = max(norm, @norm_epsilon)
    Enum.map(head, &(&1 / norm))
  end

  # -- HTTP ------------------------------------------------------------------

  defp post(config, path, json) do
    opts =
      [
        url: String.trim_trailing(config.endpoint, "/") <> path,
        json: json,
        receive_timeout: config.receive_timeout_ms,
        retry: config.retry,
        max_retries: 2,
        retry_delay: 250
      ]
      |> Keyword.merge(config.req_options)

    case Req.post(opts) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:error, "non-JSON body: #{inspect(body, limit: 5)}"}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "HTTP #{status}: #{inspect(body, limit: 10)}"}

      {:error, exception} ->
        {:error, exception}
    end
  end
end
