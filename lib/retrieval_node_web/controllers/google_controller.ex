defmodule RetrievalNodeWeb.GoogleController do
  @moduledoc "Where Google sends the browser after a consent (`GoogleConsent`)."
  use RetrievalNodeWeb, :controller

  alias RetrievalNodeWeb.GoogleConsent

  # Redirects, so the code doesn't stay in the address bar.
  def callback(conn, _params) do
    {kind, message} = GoogleConsent.finish(conn.query_params)
    flash = if kind == :ok, do: :info, else: :error
    conn |> put_flash(flash, message) |> redirect(to: ~p"/settings")
  end
end
