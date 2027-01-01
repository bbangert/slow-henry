defmodule RetrievalNodeWeb.GoogleConsentTest do
  @moduledoc "The address Google sends the browser to."
  # async: false: the application env, and the data directory.
  use RetrievalNodeWeb.ConnCase, async: false
  use RetrievalNode.SecretsCase

  alias RetrievalNode.Google.OAuth
  alias RetrievalNodeWeb.GoogleConsent

  setup do
    previous = Application.get_env(:retrieval_node, :google_req_options, [])
    test = self()

    Application.put_all_env(
      retrieval_node: [
        google: [client_id: "cid", client_secret: "csecret"],
        google_req_options: [plug: {Req.Test, __MODULE__}],
        settings_writable: true
      ]
    )

    on_exit(fn ->
      Application.put_env(:retrieval_node, :google_req_options, previous)
      Application.delete_env(:retrieval_node, :settings_writable)
      OAuth.invalidate()
    end)

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, :exchanged)
      Req.Test.json(conn, %{"access_token" => "a", "expires_in" => 9, "refresh_token" => "r"})
    end)

    Req.Test.allow(__MODULE__, self(), Process.whereis(OAuth))
  end

  defp start do
    {:url, url} = GoogleConsent.start()
    URI.decode_query(URI.parse(url).query)
  end

  defp flash(conn), do: conn.assigns.flash

  test "stores the token and leaves the address", %{conn: conn} do
    asked = start()
    assert asked["redirect_uri"] == "http://localhost:4002/google/callback"

    # Whatever the request says its host is.
    conn =
      %{conn | host: "evil.example"}
      |> get(~p"/google/callback?#{%{state: asked["state"], code: "c"}}")

    assert redirected_to(conn) == "/settings"
    assert flash(conn) == %{"info" => "Connected to Google Drive."}
    assert OAuth.status() == {:ok, :secrets}
  end

  test "without a sign-in under way nothing is asked or stored", %{conn: conn} do
    for query <- ["", "?code=c", "?state=guess&code=c", "?state[a]=b&code=c"] do
      conn = get(conn, "/google/callback" <> query)
      assert redirected_to(conn) == "/settings"
      assert flash(conn)["error"] =~ "Start again"
    end

    refute_received :exchanged
    assert {:error, _} = OAuth.status()
  end

  test "read-only settings refuse it, whoever started it", %{conn: conn} do
    asked = start()
    Application.delete_env(:retrieval_node, :settings_writable)

    conn = get(conn, ~p"/google/callback?#{%{state: asked["state"], code: "c"}}")
    assert flash(conn) == %{"error" => "Settings are read-only on this server."}
    refute_received :exchanged
    assert {:error, _} = OAuth.status()
  end

  test "every reason has a description" do
    for reason <- [
          :set_by_environment,
          :invalid_state,
          :denied,
          :drive_not_granted,
          :no_refresh_token,
          :invalid_response,
          {:not_configured, ["GOOGLE_CLIENT_ID"]},
          {:google_oauth, 400, "invalid_grant"},
          {:google_oauth, 401, :unknown},
          {:secrets, :unreadable},
          {:secrets, :eacces},
          %Req.TransportError{reason: :econnrefused}
        ] do
      assert is_binary(GoogleConsent.describe(reason))
    end
  end
end
