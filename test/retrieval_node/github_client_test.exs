defmodule RetrievalNode.GitHubClientTest do
  # async: false — application env (token, Req.Test plug).
  use ExUnit.Case, async: false

  alias RetrievalNode.GitHub
  alias RetrievalNode.GitHub.{Client, Cooldown}

  @token "github_pat_very_secret"

  setup do
    for {key, value} <- [github: [token: @token], github_req_options: [plug: {Req.Test, Client}]] do
      prev = Application.get_env(:retrieval_node, key, [])
      Application.put_env(:retrieval_node, key, value)
      on_exit(fn -> Application.put_env(:retrieval_node, key, prev) end)
    end

    on_exit(&Cooldown.clear/0)

    :ok
  end

  defp answer(status, body, headers \\ []) do
    Cooldown.clear()

    Req.Test.stub(Client, fn conn ->
      conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    Client.graphql("query", %{})
  end

  defp errors(type, message), do: %{"errors" => [%{"type" => type, "message" => message}]}

  test "sends the token and the variables, and returns the data" do
    Req.Test.stub(Client, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@token}"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      Req.Test.json(conn, %{"data" => Jason.decode!(body)})
    end)

    assert Client.graphql("q", %{a: 1}) ==
             {:ok, %{"query" => "q", "variables" => %{"a" => 1}}}
  end

  test "makes no request without a token" do
    Application.put_env(:retrieval_node, :github, token: " ")
    assert Client.graphql("q", %{}) == {:error, {:not_configured, ["GITHUB_TOKEN"]}}
  end

  test "waits out a rate limit, for as long as GitHub says" do
    limited = errors("RATE_LIMITED", "API rate limit exceeded")
    reset = System.os_time(:second) + 600
    exhausted = [{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", "#{reset}"}]
    secondary = %{"message" => "You have exceeded a secondary rate limit"}

    # The later of the two.
    for {status, body} <- [{200, limited}, {403, %{}}], sooner <- [[], [{"retry-after", "30"}]] do
      assert {:snooze, seconds} = answer(status, body, sooner ++ exhausted)
      assert seconds in 590..601
    end

    assert answer(403, %{}, [{"retry-after", "7200"} | exhausted]) == {:snooze, 7200}
    assert answer(403, secondary, [{"retry-after", "30"}]) == {:snooze, 30}

    # No time given: the job's own growing, finite, retries.
    assert answer(403, secondary) == {:error, :rate_limited}
    assert answer(200, limited) == {:error, :rate_limited}
    assert answer(429, %{}) == {:error, :rate_limited}
    assert answer(429, %{}, [{"retry-after", "Fri, 01 Jan 2027"}]) == {:error, :rate_limited}
  end

  test "a rate limit holds back every request, until the later of its times" do
    assert answer(429, %{}, [{"retry-after", "300"}]) == {:snooze, 300}
    # No stub call: a request would succeed.
    Req.Test.stub(Client, &Req.Test.json(&1, %{"data" => %{}}))
    assert {:snooze, seconds} = Client.graphql("q", %{})
    assert seconds in 290..301
    Cooldown.start(10)
    assert Cooldown.left() > 200

    assert answer(429, %{}) == {:error, :rate_limited}
    assert Cooldown.left() in 60..61
  end

  test "without a time, the shared wait doubles until a request succeeds" do
    for wait <- [60, 120, 240, 480, 960, 1920, 3600, 3600] do
      Cooldown.start(nil)
      assert_in_delta Cooldown.left(), wait, 2
      # The answer to a request sent before changes nothing.
      Cooldown.succeeded()
      # As if the wait were over.
      :sys.replace_state(Cooldown, fn {until, next} -> {until - wait - 1, next} end)
    end

    Req.Test.stub(Client, &Req.Test.json(&1, %{"data" => %{}}))
    assert Client.graphql("q", %{}) == {:ok, %{}}
    Cooldown.start(nil)
    assert Cooldown.left() in 59..61
  end

  test "the last request the limit allows is answered, and no other is sent" do
    # A reset in the past: the clocks differ.
    headers = [{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", "1"}]
    assert answer(200, %{"data" => %{"a" => 1}}, headers) == {:ok, %{"a" => 1}}
    assert Cooldown.left() in 60..61
  end

  test "tells a refused access, a query too costly and a dead cursor apart" do
    assert {:error, {:github_access, "No repo"}} = answer(200, errors("NOT_FOUND", "No repo"))
    assert {:error, {:github_access, "No"}} = answer(200, errors("FORBIDDEN", "No"))
    assert {:error, {:github_access, _}} = answer(401, %{"message" => "Bad credentials"})
    assert {:error, :too_costly} = answer(502, %{})
    assert {:error, :too_costly} = answer(504, %{})
    Req.Test.stub(Client, &Req.Test.transport_error(&1, :timeout))
    assert {:error, :too_costly} = Client.graphql("q", %{})

    assert {:error, :too_costly} =
             answer(200, errors("X", "Resource limits for this query exceeded"))

    assert {:error, :invalid_cursor} =
             answer(200, errors("X", "`abc` does not appear to be a valid cursor."))

    assert {:error, {:github, "Something broke"}} = answer(200, errors(nil, "Something broke"))
    assert {:error, {:github_access, "SSO needed"}} = answer(403, %{"message" => "SSO needed"})
    # Also when there is partial data.
    body = Map.put(errors("FORBIDDEN", "No"), "data", %{"repository" => %{}})
    assert {:error, {:github_access, "No"}} = answer(200, body)
  end

  test "an answer too big to hold is not read to its end" do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    Application.put_env(:retrieval_node, :github_req_options, url: "http://127.0.0.1:#{port}")

    # Sends more than the limit, and never the rest it announced.
    start_supervised!(
      {Task,
       fn ->
         {:ok, conn} = :gen_tcp.accept(socket)
         :ok = :gen_tcp.send(conn, "HTTP/1.1 200 OK\r\ncontent-length: 99000000\r\n\r\n")
         for _ <- 1..33, do: :gen_tcp.send(conn, String.duplicate("x", 1024 * 1024))
         Process.sleep(:infinity)
       end}
    )

    assert Client.graphql("q", %{}) == {:error, :too_costly}
  end

  test "no error holds the token or a whole body" do
    long = String.duplicate("x", 5_000)

    Req.Test.stub(Client, &Plug.Conn.send_resp(&1, 500, long))
    http = Client.graphql("q", %{})
    Req.Test.stub(Client, &Req.Test.transport_error(&1, :econnrefused))
    transport = Client.graphql("q", %{})

    for error <- [http, transport, answer(200, errors("X", long)), answer(200, [long])] do
      assert {:error, _} = error
      assert byte_size(inspect(error)) < 500
      refute inspect(error) =~ @token
    end
  end

  test "an invalid token is not quoted in the error" do
    Application.put_env(:retrieval_node, :github, token: "github_pat_old\ngithub_pat_new")
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    # No plug: the real HTTP client refuses the header.
    Application.put_env(:retrieval_node, :github_req_options, url: "http://127.0.0.1:#{port}")

    assert {:error, {:github_request, _}} = error = Client.graphql("q", %{})
    refute inspect(error) =~ "github_pat"
  end

  test "repo/1 reads the owner and the name of a github.com clone URL only" do
    for url <- ~w(https://github.com/acme/app.git https://github.com/acme/app
                 https://GitHub.com/acme/app/ https://user:pass@github.com/acme/app.git
                 ssh://git@github.com/acme/app.git git@github.com:acme/app.git),
        do: assert(GitHub.repo(url) == {"acme", "app"})

    assert GitHub.repo("https://github.com/acme/app.js.git") == {"acme", "app.js"}

    for url <- ~w(https://gitlab.com/acme/app.git https://github.com.evil.test/acme/app.git
                 https://evil.test/github.com/acme/app https://evil.test/@github.com/acme/app
                 https://github.com/acme https://evil.test?@github.com/acme/app
                 https://evil.test#@github.com/acme/app https://evil.test\\@github.com/acme/app
                 file:///srv/app.git),
        do: assert(GitHub.repo(url) == nil)
  end
end
