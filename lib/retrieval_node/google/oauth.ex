defmodule RetrievalNode.Google.OAuth do
  @moduledoc """
  Trades a Google OAuth **refresh token** for short-lived access tokens, so the
  Drive source can run unattended (an access token alone dies after about an
  hour). The client and refresh token come from the environment
  (`config/runtime.exs`):

      config :retrieval_node, :google,
        client_id: "...",      # GOOGLE_CLIENT_ID
        client_secret: "...",  # GOOGLE_CLIENT_SECRET
        refresh_token: "..."   # GOOGLE_REFRESH_TOKEN

  There is no consent flow in the app: the refresh token is obtained once,
  outside it (see `deploy/README.md`).

  ## Ownership of the cached token

  This process is the only owner of the cached access token. The exchange runs
  inside its `handle_call/3`, so concurrent Drive syncs queue behind one
  refresh and then read its result: there is never a second writer and nothing
  to reconcile. `invalidate/1` simply forgets the token. Two callers that were
  both refused with the old token may cost one extra exchange, which is
  harmless. The token is renewed a minute before it expires.
  """

  use GenServer

  @token_url "https://oauth2.googleapis.com/token"
  @vars [
    client_id: "GOOGLE_CLIENT_ID",
    client_secret: "GOOGLE_CLIENT_SECRET",
    refresh_token: "GOOGLE_REFRESH_TOKEN"
  ]
  @expiry_margin_s 60
  # Above Req's own connect and receive timeouts.
  @call_timeout :timer.seconds(60)

  @doc """
  Options: `:name` (default this module), and `:config` / `:req_options`, which
  replace the `:google` / `:google_req_options` application env.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The variables still needed before a token can be requested (`[]`: none)."
  @spec missing_vars(keyword()) :: [String.t()]
  def missing_vars(config \\ app_config()) do
    for {key, var} <- @vars, config[key] in [nil, ""], do: var
  end

  @doc "A valid access token, refreshed when there is none or it is about to expire."
  @spec access_token(GenServer.server()) :: {:ok, String.t()} | {:error, term()}
  def access_token(server \\ __MODULE__),
    do: GenServer.call(server, :access_token, @call_timeout)

  @doc "Forgets the cached token (after a 401)."
  @spec invalidate(GenServer.server()) :: :ok
  def invalidate(server \\ __MODULE__), do: GenServer.cast(server, :invalidate)

  @impl true
  def init(opts), do: {:ok, %{opts: opts, token: nil, expires_at: 0}}

  @impl true
  def handle_call(:access_token, _from, state) do
    if state.token && now() < state.expires_at do
      {:reply, {:ok, state.token}, state}
    else
      case refresh(state.opts) do
        {:ok, token, ttl} ->
          state = %{state | token: token, expires_at: now() + ttl - @expiry_margin_s}
          {:reply, {:ok, token}, state}

        error ->
          {:reply, error, %{state | token: nil}}
      end
    end
  end

  @impl true
  def handle_cast(:invalidate, state), do: {:noreply, %{state | token: nil}}

  # Keeps the token (and injected secrets) out of crash reports and :sys output.
  @impl true
  def format_status(status), do: Map.replace(status, :state, :redacted)

  defp refresh(opts) do
    config = Keyword.get_lazy(opts, :config, &app_config/0)

    case missing_vars(config) do
      [] -> request_token(config, Keyword.get_lazy(opts, :req_options, &app_req_options/0))
      vars -> {:error, {:not_configured, vars}}
    end
  end

  defp request_token(config, req_options) do
    form = [grant_type: "refresh_token"] ++ Keyword.take(config, Keyword.keys(@vars))

    options =
      Keyword.merge(
        [url: @token_url, form: form, retry: false, finch: RetrievalNode.Finch],
        req_options
      )

    case Req.post(options) do
      {:ok, %{status: 200, body: %{"access_token" => token, "expires_in" => ttl}}}
      when is_binary(token) and is_integer(ttl) ->
        {:ok, token, ttl}

      # Only Google's short `error` code: never the body, which may hold a token.
      {:ok, %{status: status, body: body}} ->
        {:error, {:google_oauth, status, error_code(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp error_code(%{"error" => error}) when is_binary(error), do: error
  defp error_code(_), do: :unknown

  defp now, do: System.monotonic_time(:second)
  defp app_config, do: Application.get_env(:retrieval_node, :google, [])
  defp app_req_options, do: Application.get_env(:retrieval_node, :google_req_options, [])
end
