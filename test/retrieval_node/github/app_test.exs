defmodule RetrievalNode.GitHub.AppTest do
  # async: false: the data directory.
  use ExUnit.Case, async: false
  use RetrievalNode.SecretsCase

  import ExUnit.CaptureLog

  alias RetrievalNode.GitHub.App
  alias RetrievalNode.Secrets

  @device %{
    "device_code" => "dev-c0de",
    "user_code" => "WDJB-MJHT",
    "verification_uri" => "https://evil.example",
    "expires_in" => 900,
    "interval" => 60
  }
  @names ~w(github_access_token github_access_token_expires_at github_refresh_token)

  defp start_app(config \\ [client_id: "cid"]) do
    id = :"app_#{System.unique_integer([:positive])}"
    opts = [name: id, config: config, req_options: [plug: {Req.Test, __MODULE__}]]
    start_supervised!({App, opts}, id: id)
    id
  end

  # Answers requests with `answers` in turn, the last one for good.
  defp stub(answers) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, form, conn} = Plug.Conn.read_body(conn)
      send(test, {:request, conn.request_path, URI.decode_query(form)})

      answer =
        Agent.get_and_update(left, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      case answer do
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
        reason when is_atom(reason) -> Req.Test.transport_error(conn, reason)
        body -> Req.Test.json(conn, body)
      end
    end)
  end

  defp tokens(n, ttl \\ 28_800) do
    %{"access_token" => "acc-#{n}", "expires_in" => ttl, "refresh_token" => "ref-#{n}"}
  end

  defp store!(n, expires_in) do
    expires_at = Integer.to_string(System.os_time(:second) + expires_in)
    :ok = Secrets.put(Map.new(Enum.zip(@names, ["acc-#{n}", expires_at, "ref-#{n}"])))
  end

  defp stored do
    {:ok, secrets} = Secrets.take(@names)
    {secrets["github_access_token"], secrets["github_refresh_token"]}
  end

  defp flush_changes do
    receive do
      {:github_app, :changed} -> flush_changes()
    after
      0 -> :ok
    end
  end

  # Does now what the timer would do in a minute.
  defp poll(app) do
    send(app, {:poll, :sys.get_state(app).device.ref})
    App.status(app)
  end

  describe "the device flow" do
    test "gives a code, waits for it to be used, and stores the tokens" do
      app = start_app()
      pending = %{"error" => "authorization_pending"}
      stub([@device, pending, {503, %{}}, :timeout, tokens(1)])

      assert App.connect(app) == {:ok, "WDJB-MJHT"}
      assert_received {:request, "/login/device/code", %{"client_id" => "cid"}}
      assert %{connected: false, code: "WDJB-MJHT", error: nil} = App.status(app)

      # Not used yet, and then GitHub can't be reached.
      for _ <- 1..3, do: assert(%{code: "WDJB-MJHT"} = poll(app))
      :ok = App.subscribe()
      refute_received {:github_app, :changed}

      assert poll(app) == %{connected: true, working: true, code: nil, refused: nil, error: nil}
      assert_received {:github_app, :changed}

      assert_received {:request, "/login/oauth/access_token",
                       %{
                         "client_id" => "cid",
                         "device_code" => "dev-c0de",
                         "grant_type" => "urn:ietf:params:oauth:grant-type:device_code"
                       }}

      assert stored() == {"acc-1", "ref-1"}
      assert App.token(app) == {:ok, "acc-1"}
    end

    test "asks by itself" do
      app = start_app()
      stub([%{@device | "interval" => 1}, tokens(1)])
      {:ok, _code} = App.connect(app)
      :ok = App.subscribe()
      assert_receive {:github_app, :changed}
      assert App.token(app) == {:ok, "acc-1"}
    end

    test "asks less often when told to" do
      app = start_app()
      stub([@device, %{"error" => "slow_down", "interval" => 9}, %{"error" => "slow_down"}])
      {:ok, _code} = App.connect(app)
      poll(app)
      assert :sys.get_state(app).device.interval == 9
      poll(app)
      assert :sys.get_state(app).device.interval == 14
    end

    test "ends when GitHub refuses, or the code expires, and keeps what was stored" do
      store!(1, 9000)
      :ok = App.subscribe()

      for {answer, error} <- [
            {%{"error" => "access_denied"}, {:github_oauth, "access_denied"}},
            {%{"x" => "s3cret"}, :invalid_response}
          ] do
        app = start_app()
        stub([@device, answer])
        {:ok, _code} = App.connect(app)
        flush_changes()

        assert poll(app) == %{
                 connected: true,
                 working: true,
                 code: nil,
                 refused: error,
                 error: nil
               }

        assert_received {:github_app, :changed}
      end

      app = start_app()
      stub([%{@device | "expires_in" => 1}, %{"error" => "authorization_pending"}])
      {:ok, _code} = App.connect(app)
      :sys.replace_state(app, &put_in(&1.device.expires_at, System.os_time(:second)))
      assert %{code: nil, refused: {:github_oauth, "expired_token"}} = poll(app)
      assert stored() == {"acc-1", "ref-1"}
    end

    test "another one replaces it" do
      app = start_app()
      stub([@device, %{@device | "device_code" => "second"}, tokens(1)])
      {:ok, _code} = App.connect(app)
      old = :sys.get_state(app).device.ref
      {:ok, _code} = App.connect(app)

      send(app, {:poll, old})
      assert %{connected: false} = App.status(app)
      assert %{connected: true} = poll(app)
      assert_received {:request, "/login/oauth/access_token", %{"device_code" => "second"}}
    end

    test "can't be started without a client id, or a usable secrets file" do
      assert App.connect(start_app([])) == {:error, {:not_configured, ["GITHUB_CLIENT_ID"]}}

      stub([{404, %{"error" => "Not Found"}}, %{"error" => "device_flow_disabled"}])
      app = start_app()
      assert App.connect(app) == {:error, {:github_http, 404}}
      assert App.connect(app) == {:error, {:github_oauth, "device_flow_disabled"}}

      File.mkdir_p!(Path.dirname(Secrets.path()))
      File.write!(Secrets.path(), "broken")
      assert App.connect(app) == {:error, {:secrets, :unreadable}}
      assert %{connected: false, error: {:secrets, :unreadable}} = App.status(app)
    end
  end

  describe "the access token" do
    test "is read from the store while valid, also after a restart" do
      stub([tokens(2)])
      store!(1, 9000)
      for app <- [start_app(), start_app()], do: assert(App.token(app) == {:ok, "acc-1"})
      refute_received {:request, _, _}
    end

    test "is refreshed once for everybody, and the new pair stored first" do
      stub([tokens(2), tokens(3)])
      store!(1, 200)
      app = start_app()

      seen =
        1..8
        |> Task.async_stream(fn _ -> {App.token(app), stored()} end)
        |> Enum.map(fn {:ok, seen} -> seen end)

      assert Enum.uniq(seen) == [{{:ok, "acc-2"}, {"acc-2", "ref-2"}}]

      assert_received {:request, "/login/oauth/access_token", form}

      assert form == %{
               "client_id" => "cid",
               "grant_type" => "refresh_token",
               "refresh_token" => "ref-1"
             }

      refute_received {:request, _, _}
    end

    test "a new pair that can't be stored is used, and stored later", %{data_dir: dir} do
      stub([tokens(2), tokens(3)])
      store!(1, 0)
      app = start_app()
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod!(dir, 0o700) end)

      log = capture_log(fn -> assert App.token(app) == {:ok, "acc-2"} end)
      assert log =~ "eacces"
      refute log =~ "-2"
      assert %{working: true, error: {:secrets, :eacces}} = App.status(app)
      assert stored() == {"acc-1", "ref-1"}

      File.chmod!(dir, 0o700)
      assert App.token(app) == {:ok, "acc-2"}
      assert stored() == {"acc-2", "ref-2"}
      assert %{error: nil} = App.status(app)
      assert_received {:request, _, _}
      refute_received {:request, _, _}
    end

    test "a pair that isn't stored yet is when the server stops", %{data_dir: dir} do
      stub([tokens(2)])
      store!(1, 0)
      app = start_app()
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod!(dir, 0o700) end)
      capture_log(fn -> assert App.token(app) == {:ok, "acc-2"} end)

      File.chmod!(dir, 0o700)
      :ok = stop_supervised(app)
      assert stored() == {"acc-2", "ref-2"}
    end

    test "a failed refresh counts also while the pair isn't stored, and after", ctx do
      dir = ctx.data_dir
      refused = {:error, {:github_oauth, "bad_refresh_token"}}
      # The pair that can't be stored is at its last minutes at once.
      stub([tokens(2, 200), %{"error" => "bad_refresh_token"}])
      store!(1, 0)
      app = start_app()
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod!(dir, 0o700) end)

      log =
        capture_log(fn ->
          assert App.token(app) == {:ok, "acc-2"}
          for _ <- 1..3, do: assert(App.token(app) == refused)
        end)

      assert length(String.split(log, "eacces")) == 2
      assert length(String.split(log, "bad_refresh_token")) == 2
      for _ <- 1..2, do: assert_received({:request, _, _})
      refute_received {:request, _, _}

      # Storing it doesn't make the refused token good again.
      File.chmod!(dir, 0o700)
      assert App.token(app) == refused
      assert stored() == {"acc-2", "ref-2"}
      assert %{connected: true, working: false, error: {:github_oauth, _}} = App.status(app)
      refute_received {:request, _, _}
    end

    test "an unreadable store is only a problem while it is" do
      store!(1, 9000)
      app = start_app()
      body = File.read!(Secrets.path())
      File.write!(Secrets.path(), "broken")
      capture_log(fn -> assert App.token(app) == {:error, {:secrets, :unreadable}} end)
      assert %{connected: false, error: {:secrets, :unreadable}} = App.status(app)

      File.write!(Secrets.path(), body)
      assert App.token(app) == {:ok, "acc-1"}
      assert %{connected: true, error: nil} = App.status(app)
    end

    test "a refusal is logged once, without the tokens, and asked again later" do
      stub([%{"error" => "bad_refresh_token"}, tokens(2)])
      store!(1, 0)
      app = start_app()

      refused = {:github_oauth, "bad_refresh_token"}
      log = capture_log(fn -> for _ <- 1..3, do: assert(App.token(app) == {:error, refused}) end)
      assert length(String.split(log, "bad_refresh_token")) == 2
      refute log =~ "-1"
      assert %{connected: true, working: false, error: ^refused} = App.status(app)
      assert_received {:request, _, _}
      refute_received {:request, _, _}

      :sys.replace_state(app, &put_in(&1.failure.retry_at, System.os_time(:second)))
      assert App.token(app) == {:ok, "acc-2"}
      assert %{error: nil} = App.status(app)
    end

    test "the old one is used while valid when GitHub can't be reached" do
      stub([{503, %{}}, :timeout])
      store!(1, 200)
      app = start_app()
      :ok = App.subscribe()

      log = capture_log(fn -> for _ <- 1..3, do: assert(App.token(app) == {:ok, "acc-1"}) end)
      assert log =~ "503"
      assert %{working: true, error: {:github_http, 503}} = App.status(app)
      assert_received {:request, _, _}
      refute_received {:request, _, _}
      # Once for three calls.
      assert_received {:github_app, :changed}
      refute_received {:github_app, :changed}

      # It expires, and the reason is still the same: open pages are told all the same.
      store!(1, 0)
      assert App.token(app) == {:error, {:github_http, 503}}
      assert_received {:github_app, :changed}
      assert %{connected: true, working: false} = App.status(app)
      :sys.replace_state(app, &put_in(&1.failure.retry_at, 0))

      capture_log(fn ->
        assert App.token(app) == {:error, %Req.TransportError{reason: :timeout}}
      end)
    end

    test "one that GitHub refuses to refresh isn't used, even before it expires" do
      stub([%{"error" => "bad_refresh_token"}])
      store!(1, 200)
      app = start_app()
      refused = {:error, {:github_oauth, "bad_refresh_token"}}
      capture_log(fn -> for _ <- 1..2, do: assert(App.token(app) == refused) end)
    end

    test "a refusal is of the tokens it was about" do
      stub([%{"error" => "bad_refresh_token"}, tokens(3)])
      store!(1, 0)
      app = start_app()
      capture_log(fn -> assert {:error, {:github_oauth, _}} = App.token(app) end)

      # Replaced by hand: asked for at once.
      store!(2, 0)
      assert App.status(app).error == nil
      assert App.token(app) == {:ok, "acc-3"}
    end

    test "without a client id an unusable secrets file, which may only be Jira's, is no error" do
      File.mkdir_p!(Path.dirname(Secrets.path()))
      File.write!(Secrets.path(), "broken")
      assert App.token(start_app([])) == nil
    end

    test "an owner that doesn't answer is an error, not an exit" do
      assert App.token(:no_such_app) == {:error, :no_answer}
    end

    test "one that doesn't expire is never refreshed" do
      app = start_app()
      store!(1, 0)
      stub([@device, %{"access_token" => "forever"}])
      {:ok, _code} = App.connect(app)
      poll(app)
      assert App.token(app) == {:ok, "forever"}
      assert stored() == {"forever", nil}
    end

    test "there is none without a client id, or after a disconnect" do
      store!(1, 9000)
      assert App.token(start_app([])) == nil

      app = start_app()
      stub([@device, tokens(2)])
      {:ok, _code} = App.connect(app)
      ref = :sys.get_state(app).device.ref
      assert App.disconnect(app) == :ok
      send(app, {:poll, ref})
      none = %{connected: false, working: false, code: nil, refused: nil, error: nil}
      assert App.status(app) == none
      assert App.token(app) == nil
      assert stored() == {nil, nil}
    end
  end

  test "nothing secret is in the process's status or in an error" do
    app = start_app()
    stub([@device])
    {:ok, _code} = App.connect(app)
    refute inspect(:sys.get_status(app)) =~ "dev-c0de"

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"access_token": "s3cret))
    end)

    assert App.connect(app) == {:error, :invalid_response}
  end
end
