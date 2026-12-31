defmodule RetrievalNode.Embedding.LlamaCppSidecarImpl do
  @moduledoc """
  Embedding implementation that talks HTTP to an external `llama-server`
  (llama.cpp) running with `--embedding` over nomic-embed-text-v1.5, typically
  on a GPU (see `bin/embed-server`).

  Selected at runtime by `EMBEDDING_ENDPOINT` (config/runtime.exs). The server
  returns the full 768-dim mean-pooled vector; this module applies the same
  Matryoshka step as `RetrievalNode.Embedding.NxServingImpl` — keep the leading
  384 dims, L2-renormalise — so stored vectors are interchangeable, and this
  impl reports `Embedding.baseline_profile/0`: switching between the two needs
  no re-embed. That profile is a statement about the GGUF the server loads
  (nomic-embed-text-v1.5, `--pooling mean`), which this client cannot check.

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

  ## Failures

  Two exceptions, because callers respond differently (ingest pauses on an
  outage but must count a bad file against that file):

    * `RetrievalNode.Embedding.Unavailable` — the backend cannot serve anyone:
      a transport error, or a bad response while a trivial control request
      fails too.
    * `RetrievalNode.Embedding.Rejected` — the backend is serving, but not this
      input: a bad response (any non-200, malformed body, wrong count) while
      the control request succeeds.

  The control request is what tells the two apart; status codes alone do not
  (llama-server answers 400 or 500 for an oversized input, and a proxy can
  answer 4xx for everything). Nothing is retried or fallen back beyond a short
  transport retry inside `Req`.
  """

  @behaviour RetrievalNode.Embedding

  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.{Rejected, Unavailable}

  @dimensions 384
  @norm_epsilon 1.0e-12
  @tokenize_concurrency 4
  @control_timeout_ms 5_000

  @defaults [
    endpoint: nil,
    batch_size: 64,
    token_limit: 512,
    receive_timeout_ms: 60_000,
    req_options: []
  ]

  @impl true
  def profile, do: Embedding.baseline_profile()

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

    case request_embeddings(["ping"], config) do
      {:ok, _vectors} -> :ok
      {:error, failure} -> {:error, Exception.message(unavailable(failure, "/v1/embeddings"))}
    end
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
      |> Enum.map(&unwrap_tokenized!(&1, config))

    {inputs, []} =
      Enum.map_reduce(tagged, resolved, fn
        {:short, text}, rest -> {text, rest}
        {:long, _text}, [input | rest] -> {input, rest}
      end)

    inputs
  end

  defp unwrap_tokenized!({:ok, {:ok, input}}, _config), do: input

  defp unwrap_tokenized!({:ok, {:error, failure}}, config),
    do: raise_classified(failure, "/tokenize", config)

  defp unwrap_tokenized!({:exit, reason}, _config),
    do: raise(Unavailable, reason: reason, message: "llama-server /tokenize failed")

  defp tokenize(text, config) do
    limit = config.token_limit

    case post(config, "/tokenize", %{content: text, add_special: true}) do
      {:ok, %{"tokens" => [_ | _] = tokens}} when length(tokens) > limit ->
        {:ok, Enum.take(tokens, limit - 1) ++ [List.last(tokens)]}

      {:ok, %{"tokens" => tokens}} when is_list(tokens) ->
        {:ok, text}

      {:ok, other} ->
        {:error, {:response, "malformed /tokenize body: #{inspect(other, limit: 5)}"}}

      {:error, _} = error ->
        error
    end
  end

  # -- Embedding -------------------------------------------------------------

  defp embed_inputs(inputs, config) do
    case request_embeddings(inputs, config) do
      {:ok, vectors} -> vectors
      {:error, failure} -> raise_classified(failure, "/v1/embeddings", config)
    end
  end

  # One /v1/embeddings round trip with no classification: `{:ok, vectors}` or
  # `{:error, {:transport, exception} | {:response, reason}}`.
  defp request_embeddings(inputs, config) do
    with {:ok, body} <- post(config, "/v1/embeddings", %{input: inputs}) do
      parse_embeddings(body, length(inputs))
    end
  end

  defp parse_embeddings(%{"data" => data}, expected) when is_list(data) do
    if length(data) == expected do
      {:ok, data |> Enum.sort_by(&index!/1) |> Enum.with_index() |> Enum.map(&vector_at!/1)}
    else
      {:error, {:response, "expected #{expected} vectors, got #{length(data)}"}}
    end
  catch
    {:bad_response, reason} -> {:error, {:response, reason}}
  end

  defp parse_embeddings(body, _expected),
    do: {:error, {:response, "malformed /v1/embeddings body: #{inspect(body, limit: 5)}"}}

  defp vector_at!({item, position}) do
    if index!(item) != position, do: bad!("embedding indexes are not contiguous from 0")
    item |> vector!() |> renormalize()
  end

  defp index!(%{"index" => index}) when is_integer(index), do: index
  defp index!(item), do: bad!("embedding item without integer index: #{inspect(item, limit: 3)}")

  defp vector!(%{"embedding" => vec}) when is_list(vec) do
    cond do
      length(vec) < @dimensions -> bad!("vector has #{length(vec)} dims, need >= #{@dimensions}")
      not Enum.all?(vec, &is_number/1) -> bad!("vector contains non-numeric values")
      true -> vec
    end
  end

  defp vector!(item), do: bad!("embedding item without vector: #{inspect(item, limit: 3)}")

  defp bad!(reason), do: throw({:bad_response, reason})

  # -- Failure classification --------------------------------------------------

  # A transport failure is an outage by definition. For a bad response the
  # status code cannot say whose fault it is, so ask the backend: if it embeds
  # a trivial input right now, it is serving and this input is the problem.
  @spec raise_classified({:transport | :response, term()}, String.t(), map()) :: no_return()
  defp raise_classified({:transport, _} = failure, path, _config),
    do: raise(unavailable(failure, path))

  defp raise_classified({:response, reason} = failure, path, config) do
    if serving?(config) do
      raise Rejected, reason: reason, message: "llama-server #{path} rejected the input"
    else
      raise unavailable(failure, path)
    end
  end

  defp serving?(config) do
    control = %{
      config
      | retry: false,
        receive_timeout_ms: min(config.receive_timeout_ms, @control_timeout_ms)
    }

    match?({:ok, _}, request_embeddings(["ping"], control))
  end

  defp unavailable({:transport, exception}, path),
    do: Unavailable.exception(reason: exception, message: "llama-server #{path} request failed")

  defp unavailable({:response, reason}, path),
    do: Unavailable.exception(reason: reason, message: "llama-server #{path} bad response")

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
        {:error, {:response, "non-JSON body: #{inspect(body, limit: 5)}"}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:response, "HTTP #{status}: #{inspect(body, limit: 10)}"}}

      {:error, exception} ->
        {:error, {:transport, exception}}
    end
  end
end
