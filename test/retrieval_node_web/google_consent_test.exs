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

  # In the browser of `conn`, which the settings page was opened with.
  defp start(conn) do
    {:url, url} = conn |> get_session() |> GoogleConsent.browser() |> GoogleConsent.start()
    URI.decode_query(URI.parse(url).query)
  end

  defp flash(conn), do: conn.assigns.flash

  test "stores the token and leaves the address", %{conn: conn} do
    conn = get(conn, ~p"/settings")
    asked = start(conn)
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
    conn = get(conn, ~p"/settings")
    asked = start(conn)
    Application.delete_env(:retrieval_node, :settings_writable)

    conn = get(conn, ~p"/google/callback?#{%{state: asked["state"], code: "c"}}")
    assert flash(conn) == %{"error" => "Settings are read-only on this server."}
    refute_received :exchanged
    assert {:error, _} = OAuth.status()
  end

  # Somebody started it and sent the address to another person.
  test "another browser can't finish it, and is told what that means", %{conn: conn} do
    started = get(conn, ~p"/settings")
    asked = start(started)
    path = ~p"/google/callback?#{%{state: asked["state"], code: "c"}}"

    for victim <- [build_conn(), get(build_conn(), ~p"/settings")] do
      answer = get(victim, path)
      assert text_response(answer, 403) =~ "close this page"
    end

    refute_received :exchanged
    assert {:error, _} = OAuth.status()

    # Still good where it was started.
    assert started |> get(path) |> flash() == %{"info" => "Connected to Google Drive."}
  end

  test "a page from before browsers had an id asks for a reload" do
    assert {:error, "Reload this page" <> _} = GoogleConsent.start(nil)
  end

  test "every reason has a description" do
    for reason <- [
          :set_by_environment,
          :invalid_state,
          :other_browser,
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
