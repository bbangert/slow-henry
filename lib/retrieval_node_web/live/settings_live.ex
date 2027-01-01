defmodule RetrievalNodeWeb.SettingsLive do
  @moduledoc """
  Which services the sources can use, and the form that connects Jira.

  A stored secret is never sent to the browser: a service is "connected", with the
  Jira site at most. What was typed is checked with Jira (`Ingest.Jira.connect/3`)
  before it is stored, and the token is not kept in the socket.

  The form's fields are deliberately not nested (`api_token`, not
  `jira[api_token]`): a form arrives as one URL-encoded string, in which Phoenix's
  parameter filter only recognizes `token=`.
  """
  use RetrievalNodeWeb, :live_view

  alias RetrievalNode.{Embedding, GitHub}
  alias RetrievalNode.Embedding.{Health, Reembed}
  alias RetrievalNode.Google
  alias RetrievalNode.Ingest.{Drive, Jira}
  alias RetrievalNode.Jira.Credentials
  alias RetrievalNodeWeb.SettingsAccess

  on_mount SettingsAccess

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Settings",
       attempt: 0,
       jira_error: nil,
       checking_jira: false,
       google_missing: Google.OAuth.missing_vars(),
       drive_configured: Drive.configured?(),
       github_configured: GitHub.token() != nil,
       profile: Embedding.profile()
     )
     |> assign_jira()
     |> assign_jira_form("", "")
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

  # The clauses match any params: a crash report shows the arguments that didn't.
  #
  # Nothing else while a check runs: what it stores would undo it.
  @impl true
  def handle_event(_event, _params, %{assigns: %{checking_jira: true}} = socket),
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
         |> assign(:checking_jira, true)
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

  def handle_event(_event, _params, socket), do: {:noreply, socket}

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
    socket = socket |> assign(:checking_jira, false) |> assign_jira()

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

  defp describe(:invalid_site),
    do: "That isn't a Jira Cloud site. Enter its address, like you.atlassian.net."

  defp describe({:unauthorized, status, message}) do
    "Jira refused these credentials (#{Enum.join([status | List.wrap(message)], ": ")}). " <>
      "Check the email and the token. A token with scopes needs read:jira-user and read:jira-work."
  end

  defp describe({:jira_http, 404}), do: "There is no Jira at that site."
  defp describe({:jira_http, status}), do: "Jira answered with HTTP status #{status}."
  defp describe(:invalid_response), do: "That site didn't answer like Jira Cloud."

  defp describe({:secrets, reason}) when reason in [:unreadable, :not_a_regular_file],
    do:
      "The server's secrets.toml can't be used (#{reason}). Repair or remove it in the data directory."

  defp describe({:secrets, reason}),
    do: "The server can't use its secrets.toml (#{reason}). Check the data directory's owner."

  defp describe(%{__exception__: true} = error),
    do: "Jira can't be reached: #{Exception.message(error)}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:settings}>
      <.header>
        Settings
        <:subtitle>Services the sources in sources.toml can use.</:subtitle>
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
          disabled={@checking_jira}
          class="btn btn-sm btn-error btn-soft"
        >
          Disconnect
        </button>

        <.jira_form
          :if={@jira.source != :env and is_nil(@jira.error) and not @read_only}
          form={@jira_form}
          error={@jira_error}
          checking={@checking_jira}
          replacing={@jira.source == :secrets}
          connected={connected?(@socket)}
        />
      </.service>

      <.service id="google" title="Google Drive" status={google_status(@google_missing, @drive_configured)}>
        <p :if={@google_missing == []} class="opacity-70">
          Set by GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET and GOOGLE_REFRESH_TOKEN in the server's environment.
        </p>
        <p :if={@google_missing != []} class="opacity-70">
          Missing in the server's environment: {Enum.join(@google_missing, ", ")}.
        </p>
      </.service>

      <.service
        id="github"
        title="GitHub"
        status={if @github_configured, do: {:ok, "token set"}, else: {:off, "public repositories only"}}
      >
        <p class="opacity-70">
          Private repositories need GITHUB_TOKEN in the server's environment.
        </p>
      </.service>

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
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :status, :any, required: true, doc: "`{:ok | :off | :error, label}`"
  slot :inner_block, required: true

  defp service(assigns) do
    ~H"""
    <section id={@id} class="space-y-3 rounded-box border border-base-300 p-4 text-sm">
      <h2 class="flex items-center gap-2 text-base font-semibold">
        {@title}
        <span id={"#{@id}-status"} class={["badge badge-sm", badge(elem(@status, 0))]}>
          {elem(@status, 1)}
        </span>
      </h2>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :form, :any, required: true
  attr :error, :string, required: true
  attr :checking, :boolean, required: true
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
      <.button variant="primary" disabled={@checking or not @connected}>
        {if @checking, do: "Checking with Jira…", else: "Connect"}
      </.button>
    </.form>
    """
  end

  defp jira_status(%{error: error}) when is_binary(error), do: {:error, "unusable"}
  defp jira_status(%{source: :env}), do: {:ok, "connected by the environment"}
  defp jira_status(%{source: :secrets}), do: {:ok, "connected"}
  defp jira_status(%{source: nil}), do: {:off, "not connected"}

  defp google_status([], _drive), do: {:ok, "connected by the environment"}
  defp google_status(_missing, true), do: {:ok, "static token"}
  defp google_status(_missing, false), do: {:off, "not connected"}

  defp badge(:ok), do: "badge-success"
  defp badge(:off), do: "badge-ghost"
  defp badge(:error), do: "badge-error"

  defp backend_label(:ok), do: "ready"
  defp backend_label(:skipped), do: "not run by this server"
  defp backend_label({:error, %{ready: false}}), do: "still loading its model"
  defp backend_label({:error, %{reason: reason}}), do: "not answering (#{reason})"
end
