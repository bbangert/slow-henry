defmodule RetrievalNode.GitHub.App do
  @moduledoc """
  Tokens of a **GitHub App** acting for the user who connected it on the settings
  page. `RetrievalNode.GitHub.credential/0` is what uses them.

  The App's client id comes from the environment (`config/runtime.exs`):

      config :retrieval_node, :github, client_id: "..."  # GITHUB_CLIENT_ID

  There is no client secret: GitHub doesn't ask for one to refresh tokens that
  were obtained with the device flow.

  ## Connecting

  `connect/1` starts GitHub's device flow and returns a code, which the user
  enters on GitHub's own page (`verification_url/0`). This process asks GitHub for
  the result until the code is used, refused or expired. `subscribe/0` tells when
  that changes.

  ## Ownership

  An access token lasts 8 hours. Refreshing it also replaces the refresh token, and
  the old pair stops working at once, so a second writer, or a pair that is lost,
  would cost the access. This process is the only one that refreshes, stores and
  forgets them: all of it happens in its callbacks, one after the other. New tokens
  are stored in `Secrets`, as one change, before anybody gets to use them. If that
  fails they stay in this process, and are stored when the token is asked for next,
  or at the latest when the server stops.

  Nobody tells when a token stopped working before its time, because the user
  revoked it. GitHub's API answers 401 then, which `GitHub.Client` reports; to git it
  refuses the repository, as it does one the App isn't installed on.

  The access token is stored too, so a restart doesn't refresh, and neither does
  another VM that reads the file (`bin/retrieval_node eval`) while it is valid.
  """

  # Time for the request under way and one that waits behind it (20 seconds each, see
  # `post/3`), and then to store what they brought.
  use GenServer, shutdown: 45_000

  alias RetrievalNode.Secrets

  require Logger

  @device_url "https://github.com/login/device/code"
  @token_url "https://github.com/login/oauth/access_token"
  @verification_url "https://github.com/login/device"
  @device_grant "urn:ietf:params:oauth:grant-type:device_code"

  @access "github_access_token"
  @expires_at "github_access_token_expires_at"
  @refresh "github_refresh_token"
  @names [@access, @expires_at, @refresh]

  # Not to hand out a token that expires during a git command. One that runs during
  # the refresh can still be refused; the job's next attempt isn't.
  @expiry_margin_s 300
  # Callers ask for the token more than once per operation.
  @retry_after_s 30
  # The request timeout is only looked at between two reads, which each have the other.
  @request_timeout :timer.seconds(10)
  @receive_timeout :timer.seconds(5)
  # A few requests: calls wait for the ones before them.
  @call_timeout :timer.seconds(60)
  @topic "github_app"

  @type reason ::
          {:not_configured, [String.t()]}
          | {:secrets, Secrets.reason()}
          | {:github_oauth, String.t()}
          | {:github_http, pos_integer()}
          | :invalid_response
          | Exception.t()

  @typedoc """
  `code` is for the user to enter on GitHub, nil when none is waited for; `refused`
  why the last one wasn't used. `error` is why there is no token, or what will become a
  problem while there still is a valid one (`working`): it can't be refreshed or stored.
  """
  @type status :: %{
          connected: boolean(),
          working: boolean(),
          code: String.t() | nil,
          refused: reason() | nil,
          error: reason() | nil
        }

  @doc """
  Options: `:name` (default this module), and `:config` / `:req_options`, which
  replace the `:github` / `:github_oauth_req_options` application env.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Whether the App's client id is set."
  @spec client?() :: boolean()
  def client?, do: match?({:ok, _id}, client_id(app_config()))

  @doc "GitHub's page where the user enters the code."
  @spec verification_url() :: String.t()
  def verification_url, do: @verification_url

  @doc """
  A valid access token, refreshed when it is about to expire. nil when no App is
  connected; an error when one is, but has no valid token now.
  """
  @spec token(GenServer.server()) :: {:ok, String.t()} | {:error, reason() | :no_answer} | nil
  def token(server \\ __MODULE__) do
    GenServer.call(server, :token, @call_timeout)
  catch
    # Requests to GitHub before this one took too long, or the process restarts. A job
    # must be able to go on with GITHUB_TOKEN, or without any.
    :exit, _reason -> {:error, :no_answer}
  end

  @doc "Whether tokens are stored, a code is waited for, and what failed last."
  @spec status(GenServer.server()) :: status()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status, @call_timeout)

  @doc "Starts the device flow. Replaces one under way; stored tokens stay until it succeeds."
  @spec connect(GenServer.server()) :: {:ok, code :: String.t()} | {:error, reason()}
  def connect(server \\ __MODULE__), do: GenServer.call(server, :connect, @call_timeout)

  @doc "Forgets the stored tokens, and a code that is waited for."
  @spec disconnect(GenServer.server()) :: :ok | {:error, reason()}
  def disconnect(server \\ __MODULE__), do: GenServer.call(server, :disconnect, @call_timeout)

  @doc "Sends the caller `{:github_app, :changed}` when `status/1` may have changed."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(RetrievalNode.PubSub, @topic)

  @impl true
  def init(opts) do
    # For terminate/2: tokens that aren't stored yet are the only ones that work.
    Process.flag(:trap_exit, true)

    # After a restart, pages that are open still show what the last process knew: a code
    # nobody waits for any more.
    changed()

    # `store_error` is why the secrets can't be read or written. `failure` is why the
    # last refresh failed, with the refresh token it was of (another one, also when the
    # file was replaced by hand, is tried at once) and when to try that one again.
    {:ok,
     %{
       opts: opts,
       device: nil,
       refused: nil,
       unsaved: nil,
       store_error: nil,
       failure: nil,
       # Whether the last caller got a token.
       served: false
     }}
  end

  @impl true
  def terminate(_reason, state), do: save(state)

  @impl true
  def handle_call(:token, _from, state) do
    {token, new} = valid_token(save(state))
    new = %{new | served: match?({:ok, _token}, token)}
    # A token can also expire while the reason it can't be refreshed stays the same.
    if {new.served, problems(new)} != {state.served, problems(state)}, do: changed()
    {:reply, token, new}
  end

  def handle_call(:status, _from, state) do
    {connected?, working?, error} =
      case tokens(state) do
        {:ok, nil} -> {false, false, nil}
        {:ok, tokens} -> {true, working?(tokens, state), problem(tokens, state)}
        error -> {false, false, reason(error)}
      end

    code = state.device && state.device.user_code

    status = %{
      connected: connected?,
      working: working?,
      code: code,
      refused: state.refused,
      error: error
    }

    {:reply, status, state}
  end

  def handle_call(:connect, _from, state) do
    with {:ok, id} <- client_id(config(state)),
         # Not after the user went through it: the tokens couldn't be kept.
         {:ok, _tokens} <- tokens(state),
         {:ok, body} <- post(@device_url, [client_id: id], state),
         {:ok, device} <- device(body) do
      changed()
      {:reply, {:ok, device.user_code}, wait(%{state | device: device, refused: nil})}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(:disconnect, _from, state) do
    case put(Map.new(@names, &{&1, nil})) do
      :ok ->
        changed()
        none = %{device: nil, refused: nil, unsaved: nil, store_error: nil, failure: nil}
        {:reply, :ok, Map.merge(state, none)}

      error ->
        {:reply, error, state}
    end
  end

  # Of a device flow that was replaced or given up when `ref` is another one.
  @impl true
  def handle_info({:poll, ref}, %{device: %{ref: ref}} = state), do: {:noreply, poll(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # Keeps the tokens out of crash reports and :sys output.
  @impl true
  def format_status(status), do: Map.replace(status, :state, :redacted)

  ## The device flow

  defp device(%{"device_code" => code, "user_code" => user_code} = body)
       when is_binary(code) and is_binary(user_code) do
    {:ok,
     %{
       ref: make_ref(),
       code: code,
       user_code: user_code,
       interval: seconds(body["interval"], 5),
       expires_at: now() + seconds(body["expires_in"], 900)
     }}
  end

  defp device(body), do: refused(body)

  defp wait(%{device: device} = state) do
    Process.send_after(self(), {:poll, device.ref}, :timer.seconds(device.interval))
    state
  end

  defp poll(%{device: device} = state) do
    with {:ok, id} <- client_id(config(state)),
         form = [client_id: id, device_code: device.code, grant_type: @device_grant],
         {:ok, body} <- post(@token_url, form, state) do
      polled(body, state)
    else
      # GitHub can't be reached just now.
      {:error, _reason} -> wait_on(state)
    end
  end

  defp polled(%{"error" => "authorization_pending"}, state), do: wait_on(state)

  # Every request from now on has to keep the longer distance.
  defp polled(%{"error" => "slow_down"} = body, %{device: device} = state) do
    interval = seconds(body["interval"], device.interval + 5)
    wait_on(%{state | device: %{device | interval: interval}})
  end

  defp polled(body, state) do
    case new_tokens(body) do
      {:ok, tokens} -> ended(save(%{state | unsaved: tokens, failure: nil}))
      error -> ended(%{state | refused: reason(error)})
    end
  end

  defp wait_on(%{device: device} = state) do
    if now() < device.expires_at,
      do: wait(state),
      else: ended(%{state | refused: {:github_oauth, "expired_token"}})
  end

  defp ended(state) do
    changed()
    %{state | device: nil}
  end

  defp changed,
    do: Phoenix.PubSub.broadcast(RetrievalNode.PubSub, @topic, {:github_app, :changed})

  ## The tokens: a map of `Secrets` names and values

  defp valid_token(state) do
    # The client id first: without one there is no App, whatever the secrets file is like.
    with {:ok, id} <- client_id(config(state)),
         {:ok, %{} = tokens} <- tokens(state) do
      cond do
        valid_for?(tokens, @expiry_margin_s) -> {{:ok, tokens[@access]}, readable(state)}
        retry_later?(tokens, state) -> {unrefreshed(tokens, state.failure.reason), state}
        true -> refresh(tokens, id, state)
      end
    else
      {:ok, nil} -> {nil, state}
      {:error, {:not_configured, _}} -> {nil, state}
      error -> {error, store_failed(reason(error), state)}
    end
  end

  # When only the refresh failed, the old token is good until it expires. Not when
  # GitHub refused it: the pair was replaced or revoked.
  defp unrefreshed(_tokens, {:github_oauth, _code} = reason), do: {:error, reason}

  defp unrefreshed(tokens, reason),
    do: if(valid_for?(tokens, 0), do: {:ok, tokens[@access]}, else: {:error, reason})

  # Only tokens that can't be stored yet are a problem while there is a valid one.
  defp readable(%{unsaved: nil} = state), do: %{state | store_error: nil, failure: nil}
  defp readable(state), do: %{state | failure: nil}

  # An App can be set to give tokens that don't expire.
  defp valid_for?(tokens, seconds) do
    case tokens[@expires_at] && Integer.parse(tokens[@expires_at]) do
      nil -> true
      {at, ""} -> now() < at - seconds
      _ -> false
    end
  end

  defp refresh(tokens, id, state) do
    form = [client_id: id, grant_type: "refresh_token", refresh_token: tokens[@refresh]]

    with {:ok, body} <- post(@token_url, form, state),
         {:ok, new} <- new_tokens(body) do
      {{:ok, new[@access]}, save(%{state | unsaved: new, failure: nil})}
    else
      error ->
        reason = reason(error)
        failure = %{reason: reason, of: tokens[@refresh], retry_at: now() + @retry_after_s}
        if {reason, failure.of} != last_failure(state), do: warn(reason)
        {unrefreshed(tokens, reason), %{state | failure: failure}}
    end
  end

  defp failed?(tokens, %{failure: failure}),
    do: failure != nil and failure.of == tokens[@refresh]

  defp retry_later?(tokens, state),
    do: failed?(tokens, state) and now() < state.failure.retry_at

  defp last_failure(%{failure: nil}), do: nil
  defp last_failure(%{failure: failure}), do: {failure.reason, failure.of}

  # What `status/1` shows while there are tokens: why they don't work, before why they
  # aren't stored.
  defp problem(tokens, state) do
    cond do
      failed?(tokens, state) -> state.failure.reason
      state.unsaved -> state.store_error
      true -> nil
    end
  end

  # An expired token that wasn't asked for since is refreshed when it is.
  defp working?(tokens, state) do
    not failed?(tokens, state) or
      match?({:ok, _token}, unrefreshed(tokens, state.failure.reason))
  end

  defp problems(state), do: {state.store_error, last_failure(state)}

  defp store_failed(reason, state) do
    if reason != state.store_error, do: warn(reason)
    %{state | store_error: reason}
  end

  defp warn(reason), do: Logger.warning("GitHub App: #{inspect(reason)}")

  defp new_tokens(%{"access_token" => access} = body) when is_binary(access) and access != "" do
    case body do
      %{"refresh_token" => refresh, "expires_in" => ttl}
      when is_binary(refresh) and is_integer(ttl) ->
        expires_at = Integer.to_string(now() + ttl)
        {:ok, %{@access => access, @expires_at => expires_at, @refresh => refresh}}

      _ ->
        {:ok, %{@access => access, @expires_at => nil, @refresh => nil}}
    end
  end

  defp new_tokens(body), do: refused(body)

  # Those that couldn't be stored are newer than the stored ones.
  defp tokens(%{unsaved: %{} = tokens}), do: {:ok, tokens}

  defp tokens(_state) do
    case Secrets.take(@names) do
      {:ok, %{@access => _} = tokens} -> {:ok, tokens}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, {:secrets, reason}}
    end
  end

  defp save(%{unsaved: nil} = state), do: state

  defp save(state) do
    case put(state.unsaved) do
      :ok -> %{state | unsaved: nil, store_error: nil}
      error -> store_failed(reason(error), state)
    end
  end

  defp put(changes) do
    with {:error, reason} <- Secrets.put(changes), do: {:error, {:secrets, reason}}
  end

  ## Requests

  # GitHub reports most errors with status 200. `error` is a short code; the body
  # may hold a token, so nothing else of it is kept.
  defp refused(%{"error" => code}) when is_binary(code), do: {:error, {:github_oauth, code}}
  defp refused(_body), do: {:error, :invalid_response}

  defp post(url, form, state) do
    options =
      Keyword.merge(
        [
          url: url,
          form: form,
          headers: [accept: "application/json"],
          retry: false,
          redirect: false,
          finch: [name: RetrievalNode.Finch],
          request_timeout: @request_timeout,
          receive_timeout: @receive_timeout
        ],
        Keyword.get_lazy(state.opts, :req_options, &app_req_options/0)
      )

    case Req.post(options) do
      {:ok, %{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %{status: 200}} -> {:error, :invalid_response}
      {:ok, %{status: status}} -> {:error, {:github_http, status}}
      {:error, %m{} = error} when m in [Req.TransportError, Req.HTTPError] -> {:error, error}
      # Other exceptions may hold the response (a body that isn't JSON).
      {:error, _exception} -> {:error, :invalid_response}
    end
  end

  defp client_id(config) do
    case config[:client_id] do
      id when id in [nil, ""] -> {:error, {:not_configured, ["GITHUB_CLIENT_ID"]}}
      id -> {:ok, id}
    end
  end

  defp reason({:error, reason}), do: reason

  defp seconds(value, _default) when is_integer(value) and value > 0, do: value
  defp seconds(_value, default), do: default

  # Not monotonic: the expiry is stored.
  defp now, do: System.os_time(:second)
  defp config(state), do: Keyword.get_lazy(state.opts, :config, &app_config/0)
  defp app_config, do: Application.get_env(:retrieval_node, :github, [])
  defp app_req_options, do: Application.get_env(:retrieval_node, :github_oauth_req_options, [])
end
