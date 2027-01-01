defmodule RetrievalNodeWeb.SettingsAccess do
  @moduledoc """
  The guard of the pages that change credentials or sources: an `on_mount` hook.

  The app has no authentication, so whoever can reach the port can use these pages.
  They only show their status unless the operator sets `SETTINGS_WRITABLE=true`
  (`config :retrieval_node, :settings_writable`). The hook assigns `@read_only`,
  for the template to leave the controls out, and stops every event before the page
  sees it, so a crafted one is refused too. Every event of these pages is therefore
  taken for a change; what isn't one (a tab, a filter) belongs in the URL.

  The hook doesn't see the events of a LiveComponent, uploads or `handle_params/3`.
  A page or controller that changes something there must check `read_only?/0`.
  """
  use Phoenix.Component

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  @doc "Whether the settings can only be looked at, which is the default."
  @spec read_only?() :: boolean()
  def read_only?, do: Application.get_env(:retrieval_node, :settings_writable, false) != true

  def on_mount(:default, _params, _session, socket) do
    socket = assign(socket, :read_only, read_only?())
    {:cont, attach_hook(socket, :read_only, :handle_event, &handle_event/3)}
  end

  defp handle_event(_event, _params, socket) do
    if read_only?(),
      do: {:halt, put_flash(socket, :error, refusal())},
      else: {:cont, socket}
  end

  @doc "What a refused change is answered with."
  @spec refusal() :: String.t()
  def refusal, do: "Settings are read-only on this server."

  @doc "Why `RetrievalNode.Secrets` can't be used, for people."
  @spec describe_secrets(RetrievalNode.Secrets.reason()) :: String.t()
  def describe_secrets(reason) when reason in [:unreadable, :not_a_regular_file] do
    "The server's secrets.toml can't be used (#{reason}). " <>
      "Repair or remove it in the data directory."
  end

  def describe_secrets(reason) do
    "The server can't use its secrets.toml (#{reason}). Check the data directory's owner."
  end

  @doc "Says why the controls are missing. Nothing when they aren't."
  attr :read_only, :boolean, required: true

  def notice(assigns) do
    ~H"""
    <div :if={@read_only} id="read-only" class="alert text-sm">
      <RetrievalNodeWeb.CoreComponents.icon name="hero-lock-closed" class="size-5" />
      <p>
        Read-only: this page has no login, so changes are off by default. To allow them to everyone who
        can open it, set <code>SETTINGS_WRITABLE=true</code> in the server's environment and restart.
      </p>
    </div>
    """
  end
end
