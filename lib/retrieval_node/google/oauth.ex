defmodule RetrievalNode.Google.OAuth do
  @moduledoc """
  Google OAuth for the Drive source: obtains a **refresh token** once, with the
  user's consent, and trades it for short-lived access tokens, so the source can
  run unattended (an access token alone dies after about an hour).

  The client (type *Desktop app*) comes from the environment
  (`config/runtime.exs`), and so may the refresh token:

      config :retrieval_node, :google,
        client_id: "...",      # GOOGLE_CLIENT_ID
        client_secret: "...",  # GOOGLE_CLIENT_SECRET
        refresh_token: "..."   # GOOGLE_REFRESH_TOKEN

  Without the last one, it is the one stored in `Secrets` after a consent on the
  settings page, read again for every exchange.

  ## Consent

  `start_consent/3` returns the Google page to open. Google sends the browser to
  the redirect URI with a code, which `finish_consent/3` exchanges. The code is
  bound to this process by PKCE and by `state`, which works once, for ten minutes,
  and only in the browser that started it: else somebody could send the page's
  address to another person, whose account would then be connected here.
  One consent is pending at a time: starting another one replaces it.

  ## Ownership

  This process is the only owner of the cached access token, of the pending
  consent and of the stored refresh token. Requests to Google run inside its
  `handle_call/3`, so concurrent Drive syncs queue behind one refresh and then
  read its result: there is never a second writer and nothing to reconcile.
  `invalidate/1` simply forgets the token. Two callers that were both refused with
  the old token may cost one extra exchange, which is harmless. The token is
  renewed a minute before it expires.
  """

  use GenServer

  alias RetrievalNode.Secrets

  @auth_url "https://accounts.google.com/o/oauth2/v2/auth"
  @token_url "https://oauth2.googleapis.com/token"
  @drive_scope "https://www.googleapis.com/auth/drive.readonly"
  @labels_scope "https://www.googleapis.com/auth/drive.labels.readonly"

  @refresh_var "GOOGLE_REFRESH_TOKEN"
  @vars [
    client_id: "GOOGLE_CLIENT_ID",
    client_secret: "GOOGLE_CLIENT_SECRET",
    refresh_token: @refresh_var
  ]
  @secret "google_refresh_token"
  @expiry_margin_s 60
  @consent_ttl_s 600
  @request_timeout :timer.seconds(15)
  # A few requests: calls wait for the ones before them.
  @call_timeout :timer.seconds(60)

  @type reason ::
          {:not_configured, [String.t()]}
          | {:secrets, Secrets.reason()}
          | {:google_oauth, pos_integer(), String.t() | :unknown}
          | :invalid_response
          | Exception.t()

  @type consent_reason ::
          reason()
          | :set_by_environment
          | :invalid_state
          | :other_browser
          | :denied
          | :no_refresh_token
          | :drive_not_granted

  @doc """
  Options: `:name` (default this module), and `:config` / `:req_options`, which
  replace the `:google` / `:google_req_options` application env.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Where the refresh token in use comes from, or why none can be used. Doesn't ask
  Google whether it still works.
  """
  @spec status(keyword()) ::
          {:ok, :env | :secrets}
          | {:error, {:not_configured, [String.t()]} | {:secrets, Secrets.reason()}}
  def status(config \\ app_config()) do
    with {:ok, source, _config} <- load(config), do: {:ok, source}
  end

  @doc """
  Tells one connected account from the next: changes with the refresh token, so also
  when the same account is connected again. nil without one.
  """
  @spec account(keyword()) :: String.t() | nil
  def account(config \\ app_config()) do
    case load(config) do
      {:ok, _source, config} -> fingerprint(config)
      _ -> nil
    end
  end

  @doc "A valid access token, refreshed when there is none or it is about to expire."
  @spec access_token(GenServer.server()) :: {:ok, String.t()} | {:error, reason()}
  def access_token(server \\ __MODULE__),
    do: GenServer.call(server, :access_token, @call_timeout)

  @doc "Forgets the cached token (after a 401)."
  @spec invalidate(GenServer.server()) :: :ok
  def invalidate(server \\ __MODULE__), do: GenServer.cast(server, :invalidate)

  @doc """
  Why the last attempt to refresh the access token of the connected account failed,
  nil if it didn't (or there was none since the start). Doesn't ask Google.
  """
  @spec last_error(GenServer.server()) :: reason() | nil
  def last_error(server \\ __MODULE__), do: GenServer.call(server, :last_error, @call_timeout)

  @doc """
  The Google page that asks for access and comes back to `redirect_uri`. `browser`
  is an id of the browser that will open it, and that only it can present.
  """
  @spec start_consent(String.t(), String.t(), GenServer.server()) ::
          {:ok, String.t()} | {:error, consent_reason()}
  def start_consent(redirect_uri, browser, server \\ __MODULE__),
    do: GenServer.call(server, {:start_consent, redirect_uri, browser}, @call_timeout)

  @doc """
  Exchanges the code Google sent to the redirect URI, given that URI's query
  parameters, and stores the refresh token, which is used from then on. Says
  whether access to Drive labels was granted too. `:other_browser` leaves the consent
  pending for the one that started it.
  """
  @spec finish_consent(map(), String.t() | nil, GenServer.server()) ::
          {:ok, %{labels: boolean()}} | {:error, consent_reason()}
  def finish_consent(params, browser, server \\ __MODULE__) do
    # A function, because a failed call puts the message in the caller's exit
    # reason, which is logged: inspecting a function doesn't show what it holds.
    GenServer.call(server, {:finish_consent, browser, fn -> params end}, @call_timeout)
  end

  @doc "Forgets the stored refresh token. The environment's stays."
  @spec disconnect(GenServer.server()) :: :ok | {:error, {:secrets, Secrets.reason()}}
  def disconnect(server \\ __MODULE__), do: GenServer.call(server, :disconnect, @call_timeout)

  @impl true
  def init(opts) do
    {:ok, %{opts: opts, token: nil, account: nil, expires_at: 0, error: nil, consent: nil}}
  end

  @impl true
  def handle_call(:access_token, _from, state) do
    # The secrets file can be replaced by hand: another account needs another token.
    account = account(config(state.opts))

    if state.token && state.account == account && now() < state.expires_at do
      {:reply, {:ok, state.token}, state}
    else
      case refresh(state.opts) do
        {:ok, token, ttl} ->
          expires_at = now() + ttl - @expiry_margin_s
          state = %{state | token: token, account: account, expires_at: expires_at, error: nil}
          {:reply, {:ok, token}, state}

        {:error, reason} = error ->
          {:reply, error, %{state | token: nil, account: account, error: reason}}
      end
    end
  end

  # Not that of an account used before.
  def handle_call(:last_error, _from, state) do
    error = if state.account == account(config(state.opts)), do: state.error
    {:reply, error, state}
  end

  def handle_call({:start_consent, redirect_uri, browser}, _from, state) do
    case client(config(state.opts)) do
      {:ok, config} ->
        consent = %{
          state: random(),
          verifier: random(),
          redirect_uri: redirect_uri,
          browser: browser,
          expires_at: now() + @consent_ttl_s
        }

        {:reply, {:ok, authorize_url(config, consent)}, %{state | consent: consent}}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:finish_consent, browser, params}, _from, %{consent: consent} = state) do
    params = params.()

    cond do
      not pending?(consent, params) ->
        {:reply, {:error, :invalid_state}, state}

      consent.browser != browser ->
        {:reply, {:error, :other_browser}, state}

      # Used up by the first answer that gets here, whatever comes of it.
      true ->
        case redeem(params, consent, state.opts) do
          {:ok, granted} ->
            {:reply, {:ok, granted}, %{state | consent: nil, token: nil, error: nil}}

          error ->
            {:reply, error, %{state | consent: nil}}
        end
    end
  end

  def handle_call(:disconnect, _from, state) do
    case store(nil) do
      :ok -> {:reply, :ok, %{state | consent: nil, token: nil, error: nil}}
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_cast(:invalidate, state), do: {:noreply, %{state | token: nil}}

  # Keeps the token (and injected secrets) out of crash reports and :sys output.
  @impl true
  def format_status(status), do: Map.replace(status, :state, :redacted)

  defp refresh(opts) do
    with {:ok, _source, config} <- load(config(opts)),
         form = [grant_type: "refresh_token"] ++ Keyword.take(config, Keyword.keys(@vars)),
         {:ok, body} <- request_token(form, opts) do
      case body do
        %{"access_token" => token, "expires_in" => ttl}
        when is_binary(token) and is_integer(ttl) ->
          {:ok, token, ttl}

        _ ->
          {:error, :invalid_response}
      end
    end
  end

  # `secure_compare/2`, since how long a wrong `state` takes must not tell how much
  # of it is right.
  defp pending?(%{state: state, expires_at: expires_at}, %{"state" => given})
       when is_binary(given),
       do: now() < expires_at and Plug.Crypto.secure_compare(state, given)

  defp pending?(_consent, _params), do: false

  defp redeem(%{"code" => code}, consent, opts) when is_binary(code) and code != "" do
    with {:ok, config} <- client(config(opts)),
         form =
           [
             grant_type: "authorization_code",
             code: code,
             code_verifier: consent.verifier,
             redirect_uri: consent.redirect_uri
           ] ++ Keyword.take(config, [:client_id, :client_secret]),
         {:ok, body} <- request_token(form, opts),
         {:ok, granted} <- granted(body),
         {:ok, refresh_token} <- refresh_token(body),
         :ok <- store(refresh_token) do
      {:ok, granted}
    end
  end

  # `error` instead of a code.
  defp redeem(_params, _consent, _opts), do: {:error, :denied}

  # The user can grant some of the scopes only. Left out, it is what was asked for
  # (RFC 6749, 5.1).
  defp granted(body) do
    scopes = String.split(body["scope"] || "#{@drive_scope} #{@labels_scope}")

    if @drive_scope in scopes,
      do: {:ok, %{labels: @labels_scope in scopes}},
      else: {:error, :drive_not_granted}
  end

  defp refresh_token(%{"refresh_token" => token}) when is_binary(token) and token != "",
    do: {:ok, token}

  defp refresh_token(_body), do: {:error, :no_refresh_token}

  defp store(refresh_token) do
    with {:error, reason} <- Secrets.put(%{@secret => refresh_token}),
         do: {:error, {:secrets, reason}}
  end

  # `offline` and `consent`: a refresh token, also when access was granted before.
  defp authorize_url(config, consent) do
    challenge = Base.url_encode64(:crypto.hash(:sha256, consent.verifier), padding: false)

    @auth_url <>
      "?" <>
      URI.encode_query(
        client_id: config[:client_id],
        redirect_uri: consent.redirect_uri,
        response_type: "code",
        scope: "#{@drive_scope} #{@labels_scope}",
        access_type: "offline",
        prompt: "consent",
        code_challenge: challenge,
        code_challenge_method: "S256",
        state: consent.state
      )
  end

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp request_token(form, opts) do
    options =
      Keyword.merge(
        [
          url: @token_url,
          form: form,
          retry: false,
          redirect: false,
          finch: [name: RetrievalNode.Finch],
          request_timeout: @request_timeout
        ],
        Keyword.get_lazy(opts, :req_options, &app_req_options/0)
      )

    case Req.post(options) do
      {:ok, %{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %{status: 200}} ->
        {:error, :invalid_response}

      # Only Google's short `error` code: never the body, which may hold a token.
      {:ok, %{status: status, body: body}} ->
        {:error, {:google_oauth, status, error_code(body)}}

      {:error, %module{} = error} when module in [Req.TransportError, Req.HTTPError] ->
        {:error, error}

      # Other exceptions may hold the response (a body that isn't JSON).
      {:error, _exception} ->
        {:error, :invalid_response}
    end
  end

  defp error_code(%{"error" => error}) when is_binary(error), do: error
  defp error_code(_), do: :unknown

  # The complete configuration. The environment's refresh token wins.
  defp load(config) do
    case missing_vars(config) do
      [] -> {:ok, :env, config}
      [@refresh_var] -> load_stored(config)
      vars -> {:error, {:not_configured, vars}}
    end
  end

  defp load_stored(config) do
    case Secrets.take([@secret]) do
      {:ok, %{@secret => token}} when token != "" ->
        {:ok, :secrets, Keyword.put(config, :refresh_token, token)}

      {:ok, _} ->
        {:error, {:not_configured, [@refresh_var]}}

      {:error, reason} ->
        {:error, {:secrets, reason}}
    end
  end

  # What a consent needs: a client, and a refresh token that it can replace.
  defp client(config) do
    case load(config) do
      {:ok, :env, _config} -> {:error, :set_by_environment}
      {:ok, :secrets, config} -> {:ok, config}
      {:error, {:not_configured, [@refresh_var]}} -> {:ok, config}
      error -> error
    end
  end

  defp fingerprint(config) do
    :sha256 |> :crypto.hash(config[:refresh_token]) |> Base.encode16() |> binary_part(0, 16)
  end

  defp missing_vars(config), do: for({key, var} <- @vars, config[key] in [nil, ""], do: var)

  defp now, do: System.monotonic_time(:second)
  defp config(opts), do: Keyword.get_lazy(opts, :config, &app_config/0)
  defp app_config, do: Application.get_env(:retrieval_node, :google, [])
  defp app_req_options, do: Application.get_env(:retrieval_node, :google_req_options, [])
end
