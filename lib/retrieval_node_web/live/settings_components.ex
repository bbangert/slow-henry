defmodule RetrievalNodeWeb.SettingsComponents do
  @moduledoc "Parts of the settings page."
  use RetrievalNodeWeb, :html

  alias RetrievalNode.GitHub.App
  alias RetrievalNodeWeb.SettingsAccess

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :status, :any, required: true, doc: "`{:ok | :off | :error, label}`"
  slot :inner_block, required: true

  def service(assigns) do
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

  defp badge(:ok), do: "badge-success"
  defp badge(:off), do: "badge-ghost"
  defp badge(:error), do: "badge-error"

  attr :app, :map,
    required: true,
    doc: "`RetrievalNode.GitHub.App.status/0`; `connected` is nil until it is known"

  attr :client, :boolean, required: true, doc: "whether the App's client id is set"
  attr :env_token, :boolean, required: true
  attr :error, :string, required: true
  attr :busy, :any, required: true
  attr :read_only, :boolean, required: true

  def github(assigns) do
    ~H"""
    <.service id="github" title="GitHub" status={github_status(@app, @client, @env_token)}>
      <p class="opacity-70">{github_note(@app, @client, @env_token)}</p>
      <p
        :if={@app.error && @client}
        id="github-failed"
        class={if @app.working, do: "text-warning", else: "text-error"}
      >
        {if @app.working, do: "It still works, but not for long. "}{describe_github(@app.error)}
      </p>

      <div :if={@client and not @read_only} class="space-y-3">
        <button
          id="connect-github"
          type="button"
          phx-click="connect_github"
          disabled={@busy != nil}
          class="btn btn-sm btn-primary"
        >
          {if @app.connected, do: "Connect again", else: "Connect"}
        </button>
        <button
          :if={@app.connected}
          id="disconnect-github"
          type="button"
          phx-click="disconnect_github"
          data-confirm="Remove the stored GitHub tokens? Private repositories stop syncing unless GITHUB_TOKEN is set; what is indexed stays."
          disabled={@busy != nil}
          class="btn btn-sm btn-error btn-soft"
        >
          Disconnect
        </button>
        <p :if={@app.code} id="github-code">
          Enter the code <code class="select-all text-base font-semibold">{@app.code}</code>
          on
          <.link href={App.verification_url()} target="_blank" rel="noopener noreferrer" class="link">
            GitHub's page</.link>
          and allow access. This page follows by itself. The code works for 15 minutes.
        </p>
        <p :if={@app.refused} id="github-refused" role="alert" class="text-error">
          {describe_github(@app.refused)}
        </p>
      </div>
      <p :if={@error} id="github-error" role="alert" class="text-error">{@error}</p>
    </.service>
    """
  end

  defp github_status(%{connected: nil}, true, _), do: {:off, "checking"}
  defp github_status(%{working: true}, true, _), do: {:ok, "connected"}
  defp github_status(%{connected: true}, true, _), do: {:error, "not working"}
  defp github_status(%{error: {:secrets, _}}, true, false), do: {:error, "unusable"}
  defp github_status(_app, _client, true), do: {:ok, "token set"}
  defp github_status(_app, _client, false), do: {:off, "public repositories only"}

  defp github_note(%{connected: nil}, true, _), do: nil

  defp github_note(%{connected: true}, true, env_token) do
    "Uses a GitHub App for the repositories it is installed on and the connected account can read." <>
      if(env_token, do: " GITHUB_TOKEN is only used if its tokens expire.", else: "")
  end

  defp github_note(_app, true, true), do: "Uses GITHUB_TOKEN until a GitHub App is connected."

  defp github_note(_app, true, false),
    do:
      "Private repositories need a connected account, or GITHUB_TOKEN in the server's environment."

  defp github_note(_app, false, true),
    do:
      "Uses GITHUB_TOKEN. Set GITHUB_CLIENT_ID in the server's environment to connect a GitHub App."

  defp github_note(_app, false, false) do
    "Private repositories need GITHUB_TOKEN in the server's environment, or GITHUB_CLIENT_ID " <>
      "to connect a GitHub App here."
  end

  @doc "Why a request to GitHub failed, for people."
  def describe_github({:not_configured, vars}),
    do: "Missing in the server's environment: #{Enum.join(vars, ", ")}."

  def describe_github({:secrets, reason}), do: SettingsAccess.describe_secrets(reason)

  def describe_github({:github_oauth, "access_denied"}),
    do: "GitHub access was refused. Try again."

  def describe_github({:github_oauth, "expired_token"}),
    do: "The code expired before it was used. Try again."

  def describe_github({:github_oauth, "device_flow_disabled"}),
    do: "The GitHub App doesn't allow this: enable the device flow in its settings."

  def describe_github({:github_oauth, "incorrect_client_credentials"}),
    do: "GitHub doesn't know the App: check GITHUB_CLIENT_ID."

  def describe_github({:github_oauth, "bad_refresh_token"}),
    do: "GitHub no longer accepts the stored tokens. Connect again."

  def describe_github({:github_oauth, code}), do: "GitHub refused the request (#{code})."

  def describe_github({:github_http, 404}),
    do: "GitHub doesn't know the App: check GITHUB_CLIENT_ID."

  def describe_github({:github_http, status}), do: "GitHub answered with HTTP status #{status}."
  def describe_github(:invalid_response), do: "GitHub's answer couldn't be read. Try again."

  def describe_github(%{__exception__: true} = error),
    do: "GitHub can't be reached: #{Exception.message(error)}"
end
