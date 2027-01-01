defmodule RetrievalNode.Google.ConsentTest do
  # async: false: the data directory.
  use ExUnit.Case, async: false
  use RetrievalNode.SecretsCase

  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Secrets

  @client [client_id: "cid", client_secret: "csecret"]
  @redirect "http://localhost:4000/google/callback"
  @drive "https://www.googleapis.com/auth/drive.readonly"
  @labels "https://www.googleapis.com/auth/drive.labels.readonly"
  @granted %{"access_token" => "first", "expires_in" => 3600, "refresh_token" => "rtok"}

  setup do
    {:ok, server: start_owner(@client)}
  end

  defp start_owner(config) do
    id = :"consent_#{System.unique_integer([:positive])}"
    opts = [name: id, config: config, req_options: [plug: {Req.Test, __MODULE__}]]
    start_supervised!({OAuth, opts}, id: id)
    id
  end

  defp stub(status, body) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, form, conn} = Plug.Conn.read_body(conn)
      send(test, {:token_request, URI.decode_query(form)})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp start(server) do
    {:ok, url} = OAuth.start_consent(@redirect, "browser", server)
    uri = URI.parse(url)
    assert {uri.scheme, uri.host} == {"https", "accounts.google.com"}
    URI.decode_query(uri.query)
  end

  defp finish(server, asked, params \\ %{"code" => "code-1"}),
    do: OAuth.finish_consent(Map.put(params, "state", asked["state"]), "browser", server)

  defp stored do
    {:ok, secrets} = Secrets.take(["google_refresh_token"])
    secrets["google_refresh_token"]
  end

  test "asks for offline read access, bound to this server", %{server: server} do
    asked = start(server)

    assert %{
             "client_id" => "cid",
             "redirect_uri" => @redirect,
             "response_type" => "code",
             "access_type" => "offline",
             "prompt" => "consent",
             "code_challenge_method" => "S256"
           } = asked

    assert String.split(asked["scope"]) == [@drive, @labels]
    refute inspect(asked) =~ "csecret"

    stub(200, @granted)
    assert finish(server, asked) == {:ok, %{labels: true}}

    assert_received {:token_request,
                     %{
                       "grant_type" => "authorization_code",
                       "code" => "code-1",
                       "client_id" => "cid",
                       "client_secret" => "csecret",
                       "redirect_uri" => @redirect,
                       "code_verifier" => verifier
                     }}

    assert String.length(verifier) in 43..128

    assert Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) ==
             asked["code_challenge"]
  end

  test "the refresh token is stored and used at once, and after a restart", %{server: server} do
    stub(200, %{"access_token" => "a", "expires_in" => 3600, "refresh_token" => "old"})
    {:ok, _} = finish(server, start(server))
    {:ok, "a"} = OAuth.access_token(server)

    # Replaces a cached access token, which could be another account's.
    stub(200, %{@granted | "access_token" => "b"})
    {:ok, _} = finish(server, start(server))
    assert stored() == "rtok"

    for server <- [server, start_owner(@client)] do
      assert {:ok, "b"} = OAuth.access_token(server)
      assert_received {:token_request, %{"refresh_token" => "rtok"}}
    end
  end

  test "a state is needed, and works once", %{server: server} do
    stub(200, @granted)
    code = %{"code" => "code-1"}

    assert OAuth.finish_consent(Map.put(code, "state", ""), "browser", server) ==
             {:error, :invalid_state}

    replaced = start(server)
    asked = start(server)

    for params <- [
          code,
          Map.put(code, "state", "guess"),
          Map.put(code, "state", %{"a" => asked["state"]}),
          Map.put(code, "state", replaced["state"])
        ] do
      assert OAuth.finish_consent(params, "browser", server) == {:error, :invalid_state}
    end

    refute_received {:token_request, _}
    assert {:ok, _} = finish(server, asked)
    assert finish(server, asked) == {:error, :invalid_state}
  end

  test "only the browser that started it can finish it", %{server: server} do
    stub(200, @granted)
    asked = start(server)
    params = %{"code" => "code-1", "state" => asked["state"]}

    for other <- ["another", "", nil],
        do: assert(OAuth.finish_consent(params, other, server) == {:error, :other_browser})

    refute_received {:token_request, _}
    assert stored() == nil
    assert {:ok, _} = finish(server, asked)
  end

  test "a state expires", %{server: server} do
    asked = start(server)

    :sys.replace_state(server, fn state ->
      put_in(state.consent.expires_at, System.monotonic_time(:second))
    end)

    assert finish(server, asked) == {:error, :invalid_state}
  end

  test "a failure uses the state up and keeps the stored token", %{server: server} do
    :ok = Secrets.put(%{"google_refresh_token" => "old"})

    for {status, body, params, reason} <- [
          {200, @granted, %{"error" => "access_denied"}, :denied},
          {200, @granted, %{"code" => %{"a" => "b"}}, :denied},
          {400, %{"error" => "invalid_grant", "x" => "s3cret"}, %{"code" => "c"},
           {:google_oauth, 400, "invalid_grant"}},
          {200, Map.delete(@granted, "refresh_token"), %{"code" => "c"}, :no_refresh_token},
          {200, Map.put(@granted, "scope", @labels), %{"code" => "c"}, :drive_not_granted},
          {200, [], %{"code" => "c"}, :invalid_response}
        ] do
      stub(status, body)
      asked = start(server)
      assert finish(server, asked, params) == {:error, reason}
      assert finish(server, asked) == {:error, :invalid_state}
      assert stored() == "old"
    end
  end

  test "an answer that isn't JSON isn't quoted in the error", %{server: server} do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"refresh_token": "s3cret))
    end)

    assert finish(server, start(server)) == {:error, :invalid_response}
  end

  test "labels can be left out", %{server: server} do
    stub(200, Map.put(@granted, "scope", @drive))
    assert finish(server, start(server)) == {:ok, %{labels: false}}
  end

  test "the environment's token wins and isn't replaced" do
    :ok = Secrets.put(%{"google_refresh_token" => "stored"})
    config = @client ++ [refresh_token: "env"]
    server = start_owner(config)

    assert OAuth.status(config) == {:ok, :env}
    assert OAuth.start_consent(@redirect, "browser", server) == {:error, :set_by_environment}

    stub(200, @granted)
    {:ok, _} = OAuth.access_token(server)
    assert_received {:token_request, %{"refresh_token" => "env"}}
  end

  test "without a client there is no consent" do
    server = start_owner(client_id: "cid")
    assert {:error, {:not_configured, vars}} = OAuth.start_consent(@redirect, "browser", server)
    assert "GOOGLE_CLIENT_SECRET" in vars
  end

  test "disconnecting forgets the token and a consent under way", %{server: server} do
    stub(200, @granted)
    {:ok, _} = finish(server, start(server))
    {:ok, _} = OAuth.access_token(server)
    asked = start(server)

    assert OAuth.disconnect(server) == :ok
    assert stored() == nil
    assert OAuth.access_token(server) == {:error, {:not_configured, ["GOOGLE_REFRESH_TOKEN"]}}
    assert finish(server, asked) == {:error, :invalid_state}
  end

  test "a refusal is of the account it was about", %{server: server} do
    stub(400, %{"error" => "invalid_grant"})
    :ok = Secrets.put(%{"google_refresh_token" => "first"})
    {:error, refusal} = OAuth.access_token(server)
    assert OAuth.last_error(server) == refusal

    # Not connected through the server: the file can be replaced by hand.
    :ok = Secrets.put(%{"google_refresh_token" => "second"})
    assert OAuth.last_error(server) == nil
  end

  test "an unusable secrets file is its own error", %{server: server} do
    File.mkdir_p!(Path.dirname(Secrets.path()))
    File.write!(Secrets.path(), "rtok")
    error = {:error, {:secrets, :unreadable}}

    assert OAuth.status(@client) == error
    assert OAuth.access_token(server) == error
    assert OAuth.start_consent(@redirect, "browser", server) == error
    assert OAuth.disconnect(server) == error
  end

  test "neither the state nor a failed call show a secret", %{server: server} do
    asked = start(server)
    refute inspect(:sys.get_status(server)) =~ asked["state"]

    gone = :"gone_#{System.unique_integer([:positive])}"
    exit = catch_exit(OAuth.finish_consent(%{"code" => "c0de"}, "browser", gone))
    refute inspect(exit) =~ "c0de"
  end
end
