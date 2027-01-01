defmodule RetrievalNodeWeb.GoogleConsent do
  @moduledoc """
  The way back from Google's consent page: to `GoogleController`, or with the
  address of that page pasted in the settings when the browser can't reach this
  server at `localhost`. Both end in `finish/2`, in the browser that started it.
  """
  use RetrievalNodeWeb, :verified_routes

  alias Plug.Conn.{InvalidQueryError, Query}
  alias RetrievalNode.Google.OAuth
  alias RetrievalNodeWeb.{Endpoint, SettingsAccess}

  @doc """
  Where Google sends the browser. Google only allows a loopback address for a
  client of type Desktop app. It comes from the configuration, never from a request.

  `localhost` rather than `127.0.0.1`, as it is the default `PHX_HOST`: a LiveView
  only connects from that host.
  """
  @spec redirect_uri() :: String.t()
  def redirect_uri, do: "http://localhost:#{Endpoint.struct_url().port}#{~p"/google/callback"}"

  @doc """
  The browser of a session, by an id that `RetrievalNodeWeb.Router` puts there. The
  session's cookie is signed, and not readable by scripts.
  """
  @spec browser(map()) :: String.t() | nil
  def browser(session), do: session["browser_id"]

  @doc "Starts a consent in `browser`: the address of Google's page."
  @spec start(String.t() | nil) :: {:url | :error, String.t()}
  # A page opened before the last update of the server.
  def start(nil), do: {:error, "Reload this page, then try again."}

  def start(browser) do
    answer(fn ->
      with {:ok, url} <- OAuth.start_consent(redirect_uri(), browser), do: {:url, url}
    end)
  end

  @doc """
  Ends it with the parameters Google added to the redirect URI. `:elsewhere` when it
  was started in another browser, or in this one at another address of the server.
  """
  @spec finish(map(), String.t() | nil) :: {:ok | :error | :elsewhere, String.t()}
  def finish(params, browser) do
    # A controller's request doesn't go through the guard of the settings page.
    if SettingsAccess.read_only?(),
      do: {:error, SettingsAccess.refusal()},
      else: answer(fn -> exchange(params, browser) end)
  end

  defp exchange(params, browser) do
    case OAuth.finish_consent(params, browser) do
      {:ok, %{labels: true}} ->
        {:ok, "Connected to Google Drive."}

      {:ok, %{labels: false}} ->
        {:ok, "Connected to Google Drive, without access to labels: include_labels won't work."}

      {:error, :other_browser} ->
        {:elsewhere, describe(:other_browser)}

      error ->
        error
    end
  end

  @doc "Forgets the stored token."
  @spec disconnect() :: {:ok | :error, String.t()}
  def disconnect do
    answer(fn -> with :ok <- OAuth.disconnect(), do: {:ok, "Google's token removed."} end)
  end

  # The token's owner answers one caller at a time, and Google may be slow. What was
  # asked may still happen later. Caught, so that the callback always redirects and
  # the code doesn't stay in the address bar.
  defp answer(ask) do
    with {:error, reason} <- ask.(), do: {:error, describe(reason)}
  catch
    :exit, _reason -> {:error, "Google takes too long to answer. Reload this page in a minute."}
  end

  @doc "The parameters in a pasted address; empty when there are none."
  @spec params(String.t()) :: map()
  def params(address) do
    case URI.new(String.trim(address)) do
      {:ok, %URI{query: query}} when is_binary(query) -> Query.decode(query)
      _ -> %{}
    end
  rescue
    InvalidQueryError -> %{}
  end

  @doc "What went wrong, for people."
  def describe(:set_by_environment),
    do: "GOOGLE_REFRESH_TOKEN is set in the server's environment. Change it there."

  def describe({:not_configured, vars}),
    do: "Missing in the server's environment: #{Enum.join(vars, ", ")}."

  def describe(:invalid_state),
    do: "This answer from Google doesn't belong to a sign-in that is under way. Start again."

  def describe(:other_browser),
    do: "This sign-in was started in another browser. Connect from this one instead."

  def describe(:denied), do: "Google didn't grant access. Start again to retry."

  def describe(:drive_not_granted),
    do: "Access to Google Drive wasn't granted. Start again and leave its box checked."

  def describe(:no_refresh_token),
    do: "Google sent no refresh token. Check that the OAuth client is of type Desktop app."

  def describe({:google_oauth, _status, "invalid_grant"}),
    do: "Google refused it as expired or revoked (invalid_grant)."

  def describe({:google_oauth, status, code}),
    do: "Google refused the request (#{status}: #{code}). Check the OAuth client."

  def describe(:invalid_response), do: "Google's answer couldn't be read. Try again."

  def describe({:secrets, reason}), do: SettingsAccess.describe_secrets(reason)

  def describe(%{__exception__: true} = error),
    do: "Google can't be reached: #{Exception.message(error)}"
end
