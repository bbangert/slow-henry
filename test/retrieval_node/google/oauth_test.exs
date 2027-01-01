defmodule RetrievalNode.Google.OAuthTest do
  # Each test runs its own token owner with injected config, so nothing global
  # is touched.
  use ExUnit.Case, async: true

  alias RetrievalNode.Google.OAuth

  @config [client_id: "cid", client_secret: "csecret", refresh_token: "rtok"]

  defp start_owner(config \\ @config) do
    name = :"oauth_#{System.unique_integer([:positive])}"

    # The owner finds this test's stubs through its `$callers`.
    start_supervised!(
      {OAuth, name: name, config: config, req_options: [plug: {Req.Test, __MODULE__}]}
    )

    name
  end

  # Answers each exchange with the next access token: "tok-1", "tok-2", ...
  defp stub_tokens(expires_in) do
    test = self()
    counter = :counters.new(1, [])

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      :counters.add(counter, 1, 1)
      send(test, {:token_request, URI.decode_query(body)})

      Req.Test.json(conn, %{
        "access_token" => "tok-#{:counters.get(counter, 1)}",
        "expires_in" => expires_in
      })
    end)
  end

  test "exchanges the refresh token once, then serves the cached token" do
    server = start_owner()
    stub_tokens(3600)

    assert {:ok, "tok-1"} = OAuth.access_token(server)

    assert_received {:token_request,
                     %{
                       "grant_type" => "refresh_token",
                       "refresh_token" => "rtok",
                       "client_id" => "cid",
                       "client_secret" => "csecret"
                     }}

    assert {:ok, "tok-1"} = OAuth.access_token(server)
    refute_received {:token_request, _}
  end

  test "concurrent callers share one exchange" do
    server = start_owner()
    stub_tokens(3600)

    results =
      1..8
      |> Task.async_stream(fn _ -> OAuth.access_token(server) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.uniq(results) == [{:ok, "tok-1"}]
    assert_received {:token_request, _}
    refute_received {:token_request, _}
  end

  test "a token within a minute of expiry is refreshed" do
    server = start_owner()
    stub_tokens(30)

    assert {:ok, "tok-1"} = OAuth.access_token(server)
    assert {:ok, "tok-2"} = OAuth.access_token(server)
  end

  test "invalidate/1 forces a new exchange" do
    server = start_owner()
    stub_tokens(3600)

    assert {:ok, "tok-1"} = OAuth.access_token(server)
    :ok = OAuth.invalidate(server)
    assert {:ok, "tok-2"} = OAuth.access_token(server)
  end

  test "a token endpoint error is returned, not cached, and leaks nothing" do
    server = start_owner()

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_grant"})
    end)

    assert {:error, {:google_oauth, 400, "invalid_grant"}} = OAuth.access_token(server)

    stub_tokens(3600)
    assert {:ok, "tok-1"} = OAuth.access_token(server)

    refute inspect(:sys.get_status(server)) =~ "tok-1"
    refute inspect(:sys.get_status(server)) =~ "csecret"
  end

  test "a 200 without a token is an error" do
    server = start_owner()
    Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{}))

    assert {:error, :invalid_response} = OAuth.access_token(server)
  end

  test "any blank or absent setting means not configured, and no request" do
    for {key, var} <- [
          client_id: "GOOGLE_CLIENT_ID",
          client_secret: "GOOGLE_CLIENT_SECRET",
          refresh_token: "GOOGLE_REFRESH_TOKEN"
        ],
        config <- [Keyword.delete(@config, key), Keyword.put(@config, key, "")] do
      assert OAuth.status(config) == {:error, {:not_configured, [var]}}

      id = System.unique_integer([:positive])
      name = :"oauth_#{id}"
      start_supervised!({OAuth, name: name, config: config}, id: id)
      assert {:error, {:not_configured, [^var]}} = OAuth.access_token(name)
    end
  end
end
