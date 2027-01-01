defmodule RetrievalNodeWeb.SettingsLive do
  @moduledoc """
  Which services the sources can use, and the way to connect Jira, Google Drive
  and GitHub.

  A stored secret is never sent to the browser: a service is "connected", with the
  Jira site at most. What was typed is checked with Jira (`Ingest.Jira.connect/3`)
  before it is stored, and the token is not kept in the socket.

  Google's consent page opens in another tab, and comes back to
  `GoogleController`. This page stays open for when it can't: the address the
  browser was sent to is then pasted here.

  The forms' fields are deliberately not nested (`api_token`, not
  `jira[api_token]`): a form arrives as one URL-encoded string, in which Phoenix's
  parameter filter only recognizes `token=`.
  """
  use RetrievalNodeWeb, :live_view

  import RetrievalNodeWeb.SettingsComponents

  alias RetrievalNode.{Embedding, GitHub}
  alias RetrievalNode.Embedding.{Health, Reembed}
  alias RetrievalNode.GitHub.App
  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Ingest.{Drive, Jira}
  alias RetrievalNode.Jira.Credentials
  alias RetrievalNodeWeb.{GoogleConsent, SettingsAccess}

  on_mount SettingsAccess

  @unknown_app %{connected: nil, working: false, code: nil, refused: nil, error: nil}
  @github_slow "GitHub takes too long to answer. Reload this page in a minute."

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: App.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Settings",
       attempt: 0,
       jira_error: nil,
       busy: nil,
       browser: GoogleConsent.browser(session),
       google_url: nil,
       google_error: nil,
       github_client: App.client?(),
       github_env_token: GitHub.env_token?(),
       github_error: nil,
       profile: Embedding.profile()
     )
     |> assign_jira()
     |> assign_jira_form("", "")
     |> assign_google()
     |> assign(:github_app, @unknown_app)
     |> assign_github()
     |> assign_async(:backend, fn -> {:ok, %{backend: Health.status()}} end)
     |> assign_async(:coverage, fn -> {:ok, %{coverage: Reembed.coverage()}} end)}
  end

  defp assign_jira(socket), do: assign(socket, :jira, jira_state())

  defp jira_state do
    case Credentials.get() do
      {:ok, credentials} -> %{source: Credentials.source(), site: site(credentials), error: nil}
      {:error, {:not_configured, _vars}} -> %{source: nil, site: nil, error: nil}
      {:error, reason} -> %{source: nil, site: nil, error: describe(reason)}
    end
  end

  # Having a token isn't enough: Google drops refresh tokens, those of an app in
  # "Testing" after a week. The last sync since the start knows; asking Google here would let
  # every visitor keep the token's owner busy.
  defp assign_google(socket) do
    socket
    |> assign(google: OAuth.status(), drive_configured: Drive.configured?())
    |> assign_async(:google_refusal, fn -> {:ok, %{google_refusal: OAuth.last_error()}} end)
  end

  # Asked in a task, as the tokens' owner may be waiting for GitHub. It also tells
  # when anything changes, here or in another tab.
  defp assign_github(socket),
    do: if(connected?(socket), do: start_async(socket, :github_app, &App.status/0), else: socket)

  # Only the host: a URL from the environment could hold a password.
  defp site(credentials),
    do: URI.parse(Credentials.site_url(credentials) || credentials.base_url).host

  # New element ids for every attempt: LiveView leaves a focused input alone, so the
  # token would stay in the page.
  defp assign_jira_form(socket, site, email) do
    attempt = socket.assigns.attempt + 1
    params = %{"site" => site, "email" => email, "api_token" => ""}
    assign(socket, attempt: attempt, jira_form: to_form(params, id: "jira-form-#{attempt}"))
  end

  # The address this browser reached the server at is one that clients can use too. It ends
  # up in a shell, and a link to this server can have any name: browsers allow `$(…)` in one.
  @impl true
  def handle_params(_params, uri, socket) do
    uri = URI.parse(uri)
    plain? = String.match?(uri.host || "", ~r/\A[A-Za-z0-9._:-]+\z/)
    base = if plain?, do: uri, else: URI.parse(RetrievalNodeWeb.Endpoint.url())
    url = &URI.to_string(%URI{scheme: base.scheme, host: base.host, port: base.port, path: &1})
    {:noreply, assign(socket, :mcp, %{code: url.("/mcp"), memory: url.("/memory/mcp")})}
  end

  # The clauses match any params: a crash report shows the arguments that didn't.
  #
  # Nothing else while a check runs: what it stores would undo it.
  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when busy != nil,
    do: {:noreply, socket}

  def handle_event("save_jira", params, socket) do
    [site, email, token] = Enum.map(~w(site email api_token), &text(params, &1))
    socket = socket |> clear_flash() |> assign(:jira_error, nil) |> assign_jira_form(site, email)

    cond do
      Credentials.source() == :env ->
        {:noreply, assign_jira(socket)}

      "" in [site, email, token] ->
        {:noreply, assign(socket, :jira_error, "Site, email and API token are all required.")}

      true ->
        {:noreply,
         socket
         |> assign(:busy, :jira)
         |> start_async(:save_jira, fn -> save_jira(site, email, token) end)}
    end
  end

  def handle_event("disconnect_jira", _params, socket) do
    case Credentials.forget() do
      :ok ->
        {:noreply,
         socket
         |> assign(:jira_error, nil)
         |> assign_jira()
         |> put_flash(:info, "Jira credentials removed.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, describe({:secrets, reason}))}
    end
  end

  def handle_event("connect_google", _params, socket),
    do: {:noreply, ask_google(socket, &GoogleConsent.start/1)}

  def handle_event("disconnect_google", _params, socket),
    do: {:noreply, ask_google(socket, fn _browser -> GoogleConsent.disconnect() end)}

  def handle_event("connect_github", _params, socket),
    do: {:noreply, ask_github(socket, &App.connect/0)}

  def handle_event("disconnect_github", _params, socket),
    do: {:noreply, ask_github(socket, &App.disconnect/0)}

  def handle_event("finish_google", params, socket) do
    answer = params |> text("google_code") |> GoogleConsent.params()

    if is_map_key(answer, "state") do
      {:noreply, ask_google(socket, &GoogleConsent.finish(answer, &1))}
    else
      message = "That isn't the address Google sent the browser to. Copy all of it."
      {:noreply, assign(socket, :google_error, message)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Not in this process: the token's owner may be waiting for Google.
  defp ask_google(%{assigns: %{browser: browser}} = socket, ask) do
    socket
    |> clear_flash()
    |> assign(busy: :google, google_error: nil)
    |> start_async(:google, fn -> ask.(browser) end)
  end

  defp ask_github(socket, ask) do
    socket
    |> clear_flash()
    |> assign(busy: :github, github_error: nil)
    |> start_async(:github, ask)
  end

  defp text(%{} = params, name) do
    case params[name] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp text(_params, _name), do: ""

  # Stored by the task, so the token never comes back to this process. Closing the
  # page stops the task, and with it a check that isn't finished.
  defp save_jira(site, email, token) do
    with {:ok, name, credentials} <- Jira.connect(site, email, token) do
      case Credentials.store(credentials) do
        :ok -> {:ok, name}
        {:error, reason} -> {:error, {:secrets, reason}}
      end
    end
  end

  @impl true
  def handle_async(:save_jira, result, socket) do
    socket = socket |> assign(:busy, nil) |> assign_jira()

    case result do
      {:ok, {:ok, name}} ->
        {:noreply,
         socket
         |> assign_jira_form("", "")
         |> put_flash(:info, "Connected to Jira as #{name}.")}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, :jira_error, describe(reason))}

      {:exit, _reason} ->
        {:noreply, assign(socket, :jira_error, "The check failed. Try again.")}
    end
  end

  # A link shown before is used up, or replaced, whatever was asked.
  def handle_async(:google, result, socket) do
    socket = socket |> assign(busy: nil, google_url: nil) |> assign_google()

    case result do
      {:ok, {:url, url}} -> {:noreply, assign(socket, :google_url, url)}
      {:ok, {:ok, message}} -> {:noreply, put_flash(socket, :info, message)}
      {:ok, {_error, message}} -> {:noreply, assign(socket, :google_error, message)}
      {:exit, _reason} -> {:noreply, assign(socket, :google_error, "That failed. Try again.")}
    end
  end

  def handle_async(:github, result, socket) do
    socket = assign(socket, :busy, nil)

    case result do
      {:ok, {:ok, _code}} ->
        {:noreply, socket}

      {:ok, :ok} ->
        {:noreply, put_flash(socket, :info, "GitHub's tokens removed.")}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, :github_error, describe_github(reason))}

      {:exit, _reason} ->
        {:noreply, assign(socket, :github_error, @github_slow)}
    end
  end

  def handle_async(:github_app, {:ok, app}, socket) do
    error = socket.assigns.github_error

    {:noreply,
     assign(socket, github_app: app, github_error: if(error != @github_slow, do: error))}
  end

  def handle_async(:github_app, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, :github_error, @github_slow)}

  @impl true
  def handle_info({:github_app, :changed}, socket), do: {:noreply, assign_github(socket)}

  defp describe(:invalid_site),
    do: "That isn't a Jira Cloud site. Enter its address, like you.atlassian.net."

  defp describe({:unauthorized, status, message}) do
    "Jira refused these credentials (#{Enum.join([status | List.wrap(message)], ": ")}). " <>
      "Check the email and the token. A token with scopes needs read:jira-user and read:jira-work."
  end

  defp describe({:jira_http, 404}), do: "There is no Jira at that site."
  defp describe({:jira_http, status}), do: "Jira answered with HTTP status #{status}."
  defp describe(:invalid_response), do: "That site didn't answer like Jira Cloud."

  defp describe({:secrets, reason}), do: SettingsAccess.describe_secrets(reason)

  defp describe(%{__exception__: true} = error),
    do: "Jira can't be reached: #{Exception.message(error)}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:settings}>
      <.header>
        Settings
        <:subtitle>
          Services the sources in sources.toml can use. <span id="version">Slow Henry {version()}</span>
        </:subtitle>
      </.header>

      <SettingsAccess.notice read_only={@read_only} />

      <.service id="jira" title="Jira" status={jira_status(@jira)}>
        <p :if={@jira.site}>Using <span class="font-medium">{@jira.site}</span>.</p>
        <p :if={@jira.source == :env} class="opacity-70">
          Set by JIRA_BASE_URL, JIRA_EMAIL and JIRA_API_TOKEN in the server's environment. Change them there and
          restart.
        </p>
        <p :if={@jira.error} id="jira-unusable" class="text-error">{@jira.error}</p>

        <button
          :if={@jira.source == :secrets and not @read_only}
          id="disconnect-jira"
          type="button"
          phx-click="disconnect_jira"
          data-confirm="Remove the stored Jira credentials? Jira sources stop syncing; what is indexed stays."
          disabled={@busy != nil}
          class="btn btn-sm btn-error btn-soft"
        >
          Disconnect
        </button>

        <.jira_form
          :if={@jira.source != :env and is_nil(@jira.error) and not @read_only}
          form={@jira_form}
          error={@jira_error}
          busy={@busy}
          replacing={@jira.source == :secrets}
          connected={connected?(@socket)}
        />
      </.service>

      <.service
        id="google"
        title="Google Drive"
        status={google_status(@google, @drive_configured, @google_refusal.result)}
      >
        <p :if={@google_refusal.result && match?({:ok, _}, @google)} id="google-refused" class="text-error">
          Drive didn't sync the last time. {GoogleConsent.describe(@google_refusal.result)}
          {if @google == {:ok, :env},
            do: "If it lasts, replace the variables.",
            else: "If it lasts, connect again."}
        </p>

        <p class="opacity-70">{google_note(@google)}</p>

        <div :if={can_connect_google?(@google) and not @read_only} class="space-y-3">
          <button
            id="connect-google"
            type="button"
            phx-click="connect_google"
            disabled={@busy != nil}
            class="btn btn-sm btn-primary"
          >
            {if match?({:ok, _}, @google), do: "Connect again", else: "Connect"}
          </button>
          <button
            :if={@google == {:ok, :secrets}}
            id="disconnect-google"
            type="button"
            phx-click="disconnect_google"
            data-confirm="Remove the stored Google token? The Drive source stops syncing; what is indexed stays."
            disabled={@busy != nil}
            class="btn btn-sm btn-error btn-soft"
          >
            Disconnect
          </button>
          <.google_consent :if={@google_url} url={@google_url} busy={@busy} />
          <p :if={@google_error} id="google-error" role="alert" class="text-error">{@google_error}</p>
        </div>
      </.service>

      <.github
        app={@github_app}
        client={@github_client}
        env_token={@github_env_token}
        error={@github_error}
        busy={@busy}
        read_only={@read_only}
      />

      <section id="index" class="space-y-2 rounded-box border border-base-300 p-4 text-sm">
        <h2 class="text-base font-semibold">Index</h2>
        <p>Embedding profile: <code class="text-xs">{@profile}</code></p>
        <.async_result :let={backend} assign={@backend}>
          <:loading><p class="opacity-60">Checking the embedding backend…</p></:loading>
          <:failed><p class="text-error">The embedding backend could not be checked.</p></:failed>
          <p id="embedding-backend">
            Embedding backend: {backend_label(backend)}
          </p>
        </.async_result>
        <.async_result :let={coverage} assign={@coverage}>
          <:loading><p class="opacity-60">Counting chunks…</p></:loading>
          <:failed><p class="text-error">The chunks could not be counted.</p></:failed>
          <p id="index-coverage">
            {coverage.total - coverage.stale} of {coverage.total} chunks use it.
            <span :if={coverage.stale > 0}>
              Redo the others with <code class="text-xs">mix rn.reembed</code>, or <code class="text-xs">RetrievalNode.Release.reembed()</code> in a release.
            </span>
          </p>
        </.async_result>
      </section>

      <.mcp code={@mcp.code} memory={@mcp.memory} />
    </Layouts.app>
    """
  end

  defp version, do: Application.spec(:retrieval_node, :vsn)

  attr :code, :string, required: true
  attr :memory, :string, required: true

  defp mcp(assigns) do
    ~H"""
    <section id="mcp" class="space-y-2 rounded-box border border-base-300 p-4 text-sm">
      <h2 class="text-base font-semibold">Connect an MCP client</h2>
      <p class="opacity-70">
        Two servers over Streamable HTTP, without a login: one searches the index, the other keeps
        memories for agents. The second is optional.
      </p>
      <p class="opacity-70">
        Memories are kept under the name of a board: put one of your choice, like the project's,
        in place of <code>my-project</code>. Agents find the memories of every board, but only
        forget those of their own.
      </p>
      <p>Claude Code:</p>
      <pre id="mcp-claude" class="select-all overflow-x-auto rounded-box bg-base-200 p-3 text-xs">{claude(@code, @memory)}</pre>
      <p>VS Code, in <code>.mcp.json</code> at the root of the workspace:</p>
      <pre id="mcp-vscode" class="select-all overflow-x-auto rounded-box bg-base-200 p-3 text-xs">{vscode(@code, @memory)}</pre>
      <p>
        Other clients: add a remote server with the address <code class="select-all">{@code}</code>.
      </p>
    </section>
    """
  end

  # Quoted: a shell takes the brackets of an IPv6 address for a pattern.
  defp claude(code, memory) do
    """
    claude mcp add --transport http slow-henry "#{code}"
    claude mcp add --transport http slow-henry-memory "#{memory}" --header "x-vagus-board: my-project"\
    """
  end

  defp vscode(code, memory) do
    server = &%{type: "http", url: &1, tools: ["*"]}
    memory = Map.put(server.(memory), :headers, %{"x-vagus-board" => "my-project"})
    servers = %{"slow-henry" => server.(code), "slow-henry-memory" => memory}
    Jason.encode!(%{mcpServers: servers}, pretty: true)
  end

  attr :form, :any, required: true
  attr :error, :string, required: true
  attr :busy, :atom, required: true, doc: "the service a check runs for; only one at a time"
  attr :replacing, :boolean, required: true
  attr :connected, :boolean, required: true

  # Posts, and only once connected: without LiveView to intercept it, the browser
  # would otherwise put the token in the URL. No phx-change, which would send the
  # token while it is typed (a reconnect therefore empties the form).
  defp jira_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@form.id}
      action={~p"/settings"}
      method="post"
      phx-submit="save_jira"
      class="max-w-md"
    >
      <p :if={@replacing} class="mb-2 opacity-70">Connect again to replace the stored credentials.</p>
      <.input field={@form[:site]} label="Site" placeholder="you.atlassian.net" required />
      <.input field={@form[:email]} type="email" label="Atlassian account email" required />
      <.input
        field={@form[:api_token]}
        type="password"
        label="API token"
        autocomplete="off"
        required
      />
      <p class="mb-3 opacity-70">
        Create one under
        <.link
          href="https://id.atlassian.com/manage-profile/security/api-tokens"
          target="_blank"
          rel="noopener noreferrer"
          class="link"
        >
          your Atlassian account's API tokens</.link>. With scopes, it needs read:jira-user and read:jira-work.
      </p>
      <p :if={@error} id="jira-error" role="alert" class="mb-3 text-error">{@error}</p>
      <.button variant="primary" disabled={@busy != nil or not @connected}>
        {if @busy == :jira, do: "Checking with Jira…", else: "Connect"}
      </.button>
    </.form>
    """
  end

  attr :url, :string, required: true
  attr :busy, :atom, required: true

  # Posts for the same reason as the Jira form: the address holds a code.
  defp google_consent(assigns) do
    ~H"""
    <ol id="google-consent" class="list-decimal space-y-3 pl-5">
      <li>
        <.link
          id="google-consent-link"
          href={@url}
          target="_blank"
          rel="noopener noreferrer"
          class="link"
        >
          Open Google's page</.link>
        and allow access to Drive, and to its labels if you filter by label.
        The link works once, for ten minutes.
      </li>
      <li>
        If you then see this site again, you are done: reload this page. If the page doesn't load, because this
        server runs on another machine, or says you are not connected yet, copy its whole address from the
        address bar and paste it here:
        <.form
          for={%{}}
          id="google-form"
          action={~p"/settings"}
          method="post"
          phx-submit="finish_google"
          class="mt-2 max-w-md"
        >
          <.input
            id="google-code"
            name="google_code"
            value=""
            label="Address"
            placeholder={GoogleConsent.redirect_uri() <> "?state=…&code=…"}
            autocomplete="off"
            required
          />
          <.button variant="primary" disabled={@busy != nil}>
            {if @busy == :google, do: "Checking with Google…", else: "Finish"}
          </.button>
        </.form>
      </li>
    </ol>
    """
  end

  defp jira_status(%{error: error}) when is_binary(error), do: {:error, "unusable"}
  defp jira_status(%{source: :env}), do: {:ok, "connected by the environment"}
  defp jira_status(%{source: :secrets}), do: {:ok, "connected"}
  defp jira_status(%{source: nil}), do: {:off, "not connected"}

  defp google_status({:ok, _source}, _drive, refusal) when refusal != nil,
    do: {:error, "not working"}

  defp google_status({:ok, :env}, _drive, _), do: {:ok, "connected by the environment"}
  defp google_status({:ok, :secrets}, _drive, _), do: {:ok, "connected"}
  defp google_status({:error, _}, true, _), do: {:ok, "static token"}
  defp google_status({:error, {:secrets, _}}, false, _), do: {:error, "unusable"}
  defp google_status({:error, _}, false, _), do: {:off, "not connected"}

  defp google_note({:ok, :env}) do
    "Set by GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET and GOOGLE_REFRESH_TOKEN in the server's environment. " <>
      "Change them there and restart."
  end

  defp google_note({:ok, :secrets}), do: "Read-only access, with a token stored on the server."

  defp google_note({:error, {:not_configured, ["GOOGLE_REFRESH_TOKEN"]}}),
    do: "The OAuth client is set. Connect an account to give it read-only access."

  defp google_note({:error, {:not_configured, vars}}) do
    "Needs an OAuth client of type Desktop app. Missing in the server's environment: " <>
      Enum.join(vars -- ["GOOGLE_REFRESH_TOKEN"], ", ") <> "."
  end

  defp google_note({:error, reason}), do: GoogleConsent.describe(reason)

  defp can_connect_google?({:ok, source}), do: source == :secrets

  defp can_connect_google?({:error, reason}),
    do: reason == {:not_configured, ["GOOGLE_REFRESH_TOKEN"]}

  defp backend_label(:ok), do: "ready"
  defp backend_label(:skipped), do: "not run by this server"
  defp backend_label({:error, %{ready: false}}), do: "still loading its model"
  defp backend_label({:error, %{reason: reason}}), do: "not answering (#{reason})"
end
