defmodule RetrievalNodeWeb.GoogleController do
  @moduledoc "Where Google sends the browser after a consent (`GoogleConsent`)."
  use RetrievalNodeWeb, :controller

  alias RetrievalNodeWeb.GoogleConsent

  # Redirects, so the code doesn't stay in the address bar. Not for a consent started
  # elsewhere: when that was this browser, at the server's other address, the form there
  # needs what is in the address bar.
  def callback(conn, _params) do
    case GoogleConsent.finish(conn.query_params, GoogleConsent.browser(get_session(conn))) do
      {:ok, message} ->
        conn |> put_flash(:info, message) |> redirect(to: ~p"/settings")

      {:error, message} ->
        conn |> put_flash(:error, message) |> redirect(to: ~p"/settings")

      {:elsewhere, _message} ->
        conn
        |> put_status(:forbidden)
        |> text("""
        Not connected yet: this sign-in was started at another address, or in another browser.

        If you started it yourself, copy the address of this page and paste it in the settings
        page where you pressed Connect, which is still open in its tab. If someone sent you to
        Google, close this page and don't give its address to anyone: with it, they could
        connect your Google account to this server.
        """)
    end
  end
end
