defmodule RetrievalNodeWeb.SettingsLiveTest do
  # async: false: the application env, and the data directory.
  use RetrievalNodeWeb.ConnCase, async: false
  use RetrievalNode.SecretsCase

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias RetrievalNode.{Embedding, GitHub, Repo, Secrets}
  alias RetrievalNode.GitHub.App
  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Jira.Credentials
  alias RetrievalNode.Memory.MCP.Identity
  alias RetrievalNode.Retrieval.{Chunk, Source}

  @env [base_url: "https://u:envpass@env.atlassian.net", email: "e@x.com", api_token: "env-t0ken"]
  @form ~s(form[phx-submit="save_jira"])
  @typed %{"site" => "you.atlassian.net", "email" => "you@example.com", "api_token" => "s3cret"}

  setup do
    put_env(:settings_writable, true)
    put_env(:jira_req_options, plug: {Req.Test, __MODULE__})
    put_env(:google_req_options, plug: {Req.Test, RetrievalNode.Google.OAuth})
    stub_google(200, %{"access_token" => "a-t0ken", "expires_in" => 3600})
    on_exit(fn -> OAuth.invalidate() end)
  end

  # Answers the token endpoint, which the token's owner calls.
  defp stub_google(status, body) do
    test = self()
    OAuth.invalidate()

    Req.Test.stub(OAuth, fn conn ->
      {:ok, form, conn} = Plug.Conn.read_body(conn)
      send(test, {:google, URI.decode_query(form)})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    Req.Test.allow(OAuth, self(), Process.whereis(OAuth))
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:retrieval_node, key)
    Application.put_env(:retrieval_node, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:retrieval_node, key, value)
        :error -> Application.delete_env(:retrieval_node, key)
      end
    end)
  end

  defp stub_jira(status, body) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:request, conn.host, conn.request_path})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp connect_jira(view, fields \\ %{}) do
    view |> form(@form, Map.merge(@typed, fields)) |> render_submit()
    render_async(view)
  end

  defp status(view, id), do: view |> element("##{id}-status") |> render() |> text()
  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  defp store! do
    :ok =
      Credentials.store(%Credentials{
        base_url: "https://old.atlassian.net",
        email: "old@example.com",
        api_token: "old-t0ken"
      })
  end

  test "is in the navigation", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert view |> element(~s(header a[href="/settings"])) |> has_element?()
  end

  describe "connecting Jira" do
    test "checks what was typed, stores it, and doesn't show it again", %{conn: conn} do
      stub_jira(200, %{"displayName" => "You Yourself"})
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert status(view, "jira") == "not connected"

      html = connect_jira(view)
      assert html =~ "Connected to Jira as You Yourself."
      assert status(view, "jira") == "connected"
      assert has_element?(view, "#jira p", "Using you.atlassian.net")

      assert {:ok, %{api_token: "s3cret", email: "you@example.com"}} = Credentials.get()

      {:ok, _view, reloaded} = live(conn, ~p"/settings")

      for page <- [html, reloaded] do
        refute page =~ "s3cret"
        refute page =~ "you@example.com"
      end

      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
               "s3cret"
    end

    test "refused credentials aren't stored, and only the token is to be typed again", %{
      conn: conn
    } do
      stub_jira(401, %{"message" => "Unauthorized; scope does not match"})
      {:ok, view, _html} = live(conn, ~p"/settings")

      html = connect_jira(view)
      assert has_element?(view, "#jira-error", "scope does not match")
      assert has_element?(view, ~s(input[name="email"][value="you@example.com"]))
      refute html =~ "s3cret"
      assert Credentials.source() == nil
    end

    test "every failure is explained", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      for {status, body, message} <- [
            {404, %{}, "There is no Jira at that site"},
            {503, %{}, "HTTP status 503"},
            {200, %{}, "didn't answer like Jira Cloud"}
          ] do
        stub_jira(status, body)
        connect_jira(view)
        assert has_element?(view, "#jira-error", message)
      end

      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :nxdomain))
      connect_jira(view)
      assert has_element?(view, "#jira-error", "Jira can't be reached")
    end

    test "only asks atlassian.net", %{conn: conn} do
      stub_jira(200, %{"displayName" => "x"})
      {:ok, view, _html} = live(conn, ~p"/settings")

      connect_jira(view, %{"site" => "http://localhost:4000/"})
      assert has_element?(view, "#jira-error", "isn't a Jira Cloud site")
      refute_received {:request, _, _}
    end

    test "odd parameters are an error like missing ones", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      for params <- [%{}, %{"site" => %{"a" => "b"}}, %{@typed | "api_token" => "  "}] do
        render_hook(view, "save_jira", params)
        assert has_element?(view, "#jira-error", "all required")
      end
    end

    test "a file that can't be written is reported", %{conn: conn, data_dir: dir} do
      stub_jira(200, %{"displayName" => "You"})
      {:ok, view, _html} = live(conn, ~p"/settings")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod!(dir, 0o700) end)

      connect_jira(view)
      assert has_element?(view, "#jira-error", "eacces")
    end

    test "an unusable secrets file is shown instead of the form", %{conn: conn} do
      store!()
      File.write!(Secrets.path(), "old-t0ken")

      {:ok, view, html} = live(conn, ~p"/settings")
      assert has_element?(view, "#jira-unusable", "secrets.toml")
      refute has_element?(view, @form)
      refute html =~ "old-t0ken"
    end

    # Without JavaScript the browser submits the form itself.
    test "the token can't end up in a URL, or in the log", %{conn: conn} do
      html = conn |> get(~p"/settings") |> html_response(200)
      form = html |> LazyHTML.from_document() |> LazyHTML.query(@form)
      assert LazyHTML.attribute(form, "method") == ["post"]
      assert [_disabled] = form |> LazyHTML.query("button") |> LazyHTML.attribute("disabled")

      # What a form event is, as the crash report of a LiveView shows it.
      message = %Phoenix.Socket.Message{
        event: "event",
        payload: %{"event" => "save_jira", "value" => URI.encode_query(@typed)}
      }

      refute inspect(message) =~ "s3cret"

      stub_jira(401, %{})
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: :warning) end)

      log =
        capture_log(fn ->
          {:ok, view, _html} = live(conn, ~p"/settings")
          connect_jira(view)
        end)

      assert log =~ "save_jira"
      refute log =~ "s3cret"
    end
  end

  describe "connected Jira" do
    test "stored credentials can be replaced and removed", %{conn: conn} do
      store!()
      {:ok, view, html} = live(conn, ~p"/settings")
      assert html =~ "old.atlassian.net"
      refute html =~ "old-t0ken"

      stub_jira(200, %{"displayName" => "You"})
      connect_jira(view)
      assert {:ok, %{api_token: "s3cret"}} = Credentials.get()

      view |> element("#disconnect-jira") |> render_click()
      assert status(view, "jira") == "not connected"
      refute has_element?(view, "#disconnect-jira")
      assert Credentials.source() == nil
    end

    test "a failed replacement keeps what was stored", %{conn: conn} do
      store!()
      stub_jira(401, %{})
      {:ok, view, _html} = live(conn, ~p"/settings")

      connect_jira(view)
      assert {:ok, %{api_token: "old-t0ken"}} = Credentials.get()

      view |> element("#disconnect-jira") |> render_click()
      refute has_element?(view, "#jira-error")
    end

    test "nothing else happens during a check", %{conn: conn} do
      store!()
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:checking, self()})
        receive do: (:answer -> Req.Test.json(conn, %{"displayName" => "You"}))
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> form(@form, @typed) |> render_submit()
      assert_receive {:checking, check}
      assert has_element?(view, "#disconnect-jira[disabled]")

      render_hook(view, "disconnect_jira", %{})
      render_hook(view, "save_jira", %{@typed | "email" => "other@example.com"})
      assert {:ok, %{api_token: "old-t0ken"}} = Credentials.get()

      send(check, :answer)
      render_async(view)
      refute_received {:checking, _}
      assert {:ok, %{email: "you@example.com"}} = Credentials.get()
    end

    # LiveView doesn't touch the value of a focused input.
    test "every attempt replaces the inputs, so none keeps a token", %{conn: conn} do
      stub_jira(401, %{})
      {:ok, view, _html} = live(conn, ~p"/settings")

      ids =
        for _ <- 1..3 do
          connect_jira(view)
          view |> element(~s(input[name="api_token"])) |> render() |> input_id()
        end

      assert Enum.uniq(ids) == ids
    end

    defp input_id(html),
      do: html |> LazyHTML.from_fragment() |> LazyHTML.attribute("id") |> hd()

    test "the environment's can't be changed here, and show no secret", %{conn: conn} do
      Application.put_env(:retrieval_node, :jira, @env)
      stub_jira(200, %{"displayName" => "x"})
      {:ok, view, html} = live(conn, ~p"/settings")

      assert status(view, "jira") == "connected by the environment"
      assert html =~ "env.atlassian.net"
      refute html =~ "envpass"
      refute html =~ "env-t0ken"
      refute has_element?(view, @form)
      refute has_element?(view, "#disconnect-jira")

      render_hook(view, "save_jira", @typed)
      render_async(view)
      refute_received {:request, _, _}
      refute File.exists?(Secrets.path())
    end
  end

  describe "Google Drive" do
    @client [client_id: "cid", client_secret: "g-s3cret"]
    @granted %{"access_token" => "a-t0ken", "expires_in" => 3600, "refresh_token" => "r-t0ken"}

    setup do
      put_env(:google, @client)
      put_env(:drive, [])
    end

    defp start_google(view) do
      view |> element("#connect-google") |> render_click()
      render_async(view)
      [url] = view |> element("#google-consent-link") |> render() |> attribute("href")
      URI.decode_query(URI.parse(url).query)
    end

    defp attribute(html, name),
      do: html |> LazyHTML.from_fragment() |> LazyHTML.attribute(name)

    defp paste(view, address) do
      view |> form("#google-form", %{"google_code" => address}) |> render_submit()
      render_async(view)
    end

    test "is connected with the address pasted from the browser", %{conn: conn} do
      stub_google(200, @granted)
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert status(view, "google") == "not connected"

      asked = start_google(view)
      query = URI.encode_query(%{"state" => asked["state"], "code" => "c0de"})
      html = paste(view, " #{asked["redirect_uri"]}?#{query}&scope=x ")

      assert html =~ "Connected to Google Drive."
      assert status(view, "google") == "connected"
      refute has_element?(view, "#google-consent")
      assert_received {:google, %{"code" => "c0de"}}
      assert OAuth.status() == {:ok, :secrets}

      {:ok, _view, reloaded} = live(conn, ~p"/settings")
      state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

      for secret <- ~w(g-s3cret a-t0ken r-t0ken c0de), shown <- [html, reloaded, state] do
        refute shown =~ secret
      end

      view |> element("#disconnect-google") |> render_click()
      render_async(view)
      assert status(view, "google") == "not connected"
      assert {:error, {:not_configured, _}} = OAuth.status()
    end

    test "another address is an error, and can be corrected", %{conn: conn} do
      stub_google(200, @granted)
      {:ok, view, _html} = live(conn, ~p"/settings")
      asked = start_google(view)

      for address <- ["c0de", "http://localhost/?a=%zz", "http://[", "?state[a]"] do
        paste(view, address)
        assert has_element?(view, "#google-error"), address
      end

      refute_received {:google, _}
      assert asked["state"]
    end

    test "a wrong state is refused", %{conn: conn} do
      stub_google(200, @granted)
      {:ok, view, _html} = live(conn, ~p"/settings")
      start_google(view)

      paste(view, "http://localhost/google/callback?state=guess&code=c0de")
      assert has_element?(view, "#google-error", "Start again")
      refute_received {:google, _}
      assert {:error, _} = OAuth.status()
    end

    test "a token that Google no longer accepts is reported, without asking", %{conn: conn} do
      stub_google(400, %{"error" => "invalid_grant"})

      for {advice, connect} <- [
            {"connect again", fn -> Secrets.put(%{"google_refresh_token" => "r-t0ken"}) end},
            {"replace the variables",
             fn -> put_env(:google, @client ++ [refresh_token: "env"]) end}
          ] do
        connect.()
        {:error, _} = OAuth.access_token()
        assert_received {:google, _}

        {:ok, view, _html} = live(conn, ~p"/settings")
        render_async(view)
        assert status(view, "google") == "not working"
        assert has_element?(view, "#google-refused", "expired or revoked")
        assert has_element?(view, "#google-refused", advice)
        refute_received {:google, _}
      end

      stub_google(200, @granted)
      {:ok, _} = OAuth.access_token()
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_async(view)
      assert status(view, "google") == "connected by the environment"
    end

    test "an address pasted in another browser than the one that started it is refused" do
      {:ok, view, _html} = live(build_conn(), ~p"/settings")
      asked = start_google(view)
      address = "http://localhost/?" <> URI.encode_query(%{state: asked["state"], code: "c0de"})

      {:ok, other, _html} = live(build_conn(), ~p"/settings")
      render_hook(other, "finish_google", %{"google_code" => address})
      render_async(other)
      assert has_element?(other, "#google-error", "another browser")
      refute_received {:google, _}

      stub_google(200, @granted)
      assert paste(view, address) =~ "Connected to Google Drive."
    end

    test "nothing else happens while Google is asked", %{conn: conn} do
      test = self()

      Req.Test.stub(OAuth, fn conn ->
        send(test, {:asked, self()})
        receive do: (:answer -> Req.Test.json(conn, @granted))
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      asked = start_google(view)
      address = "http://localhost/?" <> URI.encode_query(%{state: asked["state"], code: "c"})
      view |> form("#google-form", %{"google_code" => address}) |> render_submit()
      assert_receive {:asked, owner}

      # Any button would do nothing.
      assert has_element?(view, "main button[disabled]")
      refute has_element?(view, "main button:not([disabled])")
      for event <- ~w(connect_google disconnect_google), do: render_hook(view, event, %{})

      send(owner, :answer)
      assert render_async(view) =~ "Connected to Google Drive."
      assert OAuth.status() == {:ok, :secrets}
    end

    test "an unusable secrets file and a static token are told apart", %{conn: conn} do
      File.mkdir_p!(Path.dirname(Secrets.path()))
      File.write!(Secrets.path(), "r-t0ken")
      {:ok, view, html} = live(conn, ~p"/settings")
      assert status(view, "google") == "unusable"
      assert has_element?(view, "#google", "secrets.toml")
      refute has_element?(view, "#connect-google")
      refute html =~ "r-t0ken"

      put_env(:drive, access_token: "static")
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert status(view, "google") == "unusable"

      File.rm!(Secrets.path())
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert status(view, "google") == "static token"
    end

    test "the address can't end up in the log", %{conn: conn} do
      # What a form event is, as the crash report of a LiveView shows it.
      address = %{"google_code" => "http://localhost/?state=a&code=c0de"}
      value = URI.encode_query(address)
      payload = %{"event" => "finish_google", "value" => value}
      refute inspect(%Phoenix.Socket.Message{event: "event", payload: payload}) =~ "c0de"

      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: :warning) end)

      log =
        capture_log(fn ->
          {:ok, view, _html} = live(conn, ~p"/settings")
          start_google(view)
          paste(view, "http://localhost/google/callback?state=guess&code=c0de")
          get(conn, ~p"/google/callback?state=guess&code=c0de")
        end)

      assert log =~ "finish_google"
      assert log =~ "/google/callback"
      refute log =~ "c0de"
    end
  end

  test "read-only by default: no controls, and no event gets through", %{conn: conn} do
    store!()
    stub_jira(200, %{"displayName" => "x"})
    {:ok, open_before, _html} = live(conn, ~p"/settings")
    Application.delete_env(:retrieval_node, :settings_writable)
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(view, "#read-only", "SETTINGS_WRITABLE=true")
    assert status(view, "jira") == "connected"
    refute has_element?(view, @form)
    refute has_element?(view, "#disconnect-jira")

    for page <- [view, open_before],
        {event, params} <- [{"disconnect_jira", %{}}, {"save_jira", @typed}, {"anything", %{}}] do
      render_hook(page, event, params)
      render_async(page)
      assert has_element?(page, "#flash-error", "Settings are read-only")
      render_hook(page, "lv:clear-flash", %{})
    end

    refute_received {:request, _, _}
    assert {:ok, %{api_token: "old-t0ken"}} = Credentials.get()
  end

  test "Google and GitHub show whether the environment provides them", %{conn: conn} do
    put_env(:google, client_id: "cid")
    put_env(:drive, [])
    put_env(:github, [])
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert status(view, "google") == "not connected"
    assert has_element?(view, "#google", "environment: GOOGLE_CLIENT_SECRET.")
    refute has_element?(view, "#connect-google")
    assert status(view, "github") == "public repositories only"

    put_env(:google, client_id: "cid", client_secret: "g-s3cret", refresh_token: "g-t0ken")
    put_env(:github, token: "gh-t0ken")
    {:ok, view, html} = live(conn, ~p"/settings")

    assert status(view, "google") == "connected by the environment"
    refute has_element?(view, "#connect-google")
    refute has_element?(view, "#disconnect-google")
    assert status(view, "github") == "token set"
    for secret <- ~w(g-s3cret g-t0ken gh-t0ken), do: refute(html =~ secret)
  end

  describe "GitHub" do
    setup do
      put_env(:github, client_id: "cid")
      put_env(:github_oauth_req_options, plug: {Req.Test, App})
      on_exit(fn -> App.disconnect() end)
    end

    defp stub_github(body) do
      Req.Test.stub(App, &Req.Test.json(&1, body))
      Req.Test.allow(App, self(), Process.whereis(App))
    end

    # The page asks again once the tokens' owner says that something changed.
    defp settle(view) do
      render_async(view)
      render_async(view)
    end

    @device %{"device_code" => "dev-c0de", "user_code" => "WDJB-MJHT", "interval" => 60}
    @tokens %{"access_token" => "gh-acc", "refresh_token" => "gh-ref", "expires_in" => 28_800}

    test "is connected with a code, and the page follows by itself", %{conn: conn} do
      stub_github(@device)
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_async(view)
      assert status(view, "github") == "public repositories only"

      view |> element("#connect-github") |> render_click()
      settle(view)
      assert has_element?(view, "#github-code", "WDJB-MJHT")
      assert has_element?(view, ~s(#github-code a[href="https://github.com/login/device"]))

      stub_github(@tokens)
      send(App, {:poll, :sys.get_state(App).device.ref})
      assert %{connected: true} = App.status()
      html = settle(view)
      assert status(view, "github") == "connected"
      refute has_element?(view, "#github-code")

      state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)

      for secret <- ~w(dev-c0de gh-acc gh-ref),
          shown <- [html, state],
          do: refute(shown =~ secret)

      view |> element("#disconnect-github") |> render_click()
      settle(view)
      assert status(view, "github") == "public repositories only"
      assert GitHub.credential() == nil
    end

    test "a code is gone from open pages when its process restarts", %{conn: conn} do
      stub_github(@device)
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_async(view)
      view |> element("#connect-github") |> render_click()
      settle(view)
      assert has_element?(view, "#github-code")

      :ok = App.subscribe()
      :ok = Supervisor.terminate_child(RetrievalNode.Supervisor, App)
      {:ok, _pid} = Supervisor.restart_child(RetrievalNode.Supervisor, App)
      assert_receive {:github_app, :changed}
      settle(view)
      refute has_element?(view, "#github-code")
    end

    test "a refusal is explained", %{conn: conn} do
      stub_github(%{"error" => "device_flow_disabled"})
      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> element("#connect-github") |> render_click()
      settle(view)
      assert has_element?(view, "#github-error", "enable the device flow")
    end

    test "tokens that no longer work are reported", %{conn: conn} do
      expired = %{"github_access_token_expires_at" => "1", "github_refresh_token" => "gh-ref"}
      :ok = Secrets.put(Map.put(expired, "github_access_token", "gh-acc"))
      stub_github(%{"error" => "bad_refresh_token"})
      capture_log(fn -> assert {:error, _} = App.token() end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_async(view)
      assert status(view, "github") == "not working"
      assert has_element?(view, "#github-failed", "Connect again")
    end

    test "one that still works is connected, with a warning that it can't be refreshed", ctx do
      RetrievalNode.SecretsCase.github_unreachable()
      expires_at = Integer.to_string(System.os_time(:second) + 200)

      :ok =
        Secrets.put(%{
          "github_access_token" => "gh-acc",
          "github_access_token_expires_at" => expires_at,
          "github_refresh_token" => "gh-ref-unreachable"
        })

      capture_log(fn -> assert {:ok, "gh-acc"} = App.token() end)
      {:ok, view, _html} = live(ctx.conn, ~p"/settings")
      render_async(view)
      assert status(view, "github") == "connected"
      assert has_element?(view, "#github-failed", "still works")
    end

    test "a code isn't shown in read-only mode", %{conn: conn} do
      stub_github(@device)
      {:ok, _code} = App.connect()
      Application.delete_env(:retrieval_node, :settings_writable)
      {:ok, view, _html} = live(conn, ~p"/settings")

      refute render_async(view) =~ "WDJB-MJHT"
      refute has_element?(view, "#connect-github")
    end

    test "every reason has a description" do
      codes = ~w(access_denied expired_token device_flow_disabled incorrect_client_credentials
                 bad_refresh_token another)

      for reason <-
            [
              {:not_configured, ["GITHUB_CLIENT_ID"]},
              {:secrets, :eacces},
              {:github_http, 404},
              {:github_http, 500},
              :invalid_response,
              %Req.TransportError{reason: :timeout}
            ] ++ Enum.map(codes, &{:github_oauth, &1}) do
        assert is_binary(RetrievalNodeWeb.SettingsComponents.describe_github(reason))
      end
    end
  end

  test "MCP clients are told the address the page was opened at", %{conn: conn} do
    put_env(:settings_writable, false)
    conn = %{conn | host: "henry.lan", port: 4000}
    {:ok, view, _html} = live(conn, "http://henry.lan:4000/settings?x=1")
    assert has_element?(view, "#version", to_string(Application.spec(:retrieval_node, :vsn)))

    text = &(view |> element(&1) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text())

    assert text.("#mcp-claude") == """
           claude mcp add --transport http slow-henry "http://henry.lan:4000/mcp"
           claude mcp add --transport http slow-henry-memory "http://henry.lan:4000/memory/mcp" \
           --header "x-vagus-board: my-project"\
           """

    config = Jason.decode!(text.("#mcp-vscode"))

    # What the memory server requires is there.
    headers = config["mcpServers"]["slow-henry-memory"]["headers"]
    frame = %Anubis.Server.Frame{context: %{headers: headers, remote_ip: {127, 0, 0, 1}}}
    assert {:ok, _caller} = Identity.caller(frame)

    assert config == %{
             "mcpServers" => %{
               "slow-henry" => %{
                 "type" => "http",
                 "url" => "http://henry.lan:4000/mcp",
                 "tools" => ["*"]
               },
               "slow-henry-memory" => %{
                 "type" => "http",
                 "url" => "http://henry.lan:4000/memory/mcp",
                 "headers" => %{"x-vagus-board" => "my-project"},
                 "tools" => ["*"]
               }
             }
           }
  end

  test "a host name that a shell would run isn't in the commands", %{conn: conn} do
    for host <- ["$(id).henry.lan", "`id`.henry.lan", "a;id", "a&id"] do
      {:ok, view, _html} = live(%{conn | host: host}, "http://#{host}/settings")
      url = RetrievalNodeWeb.Endpoint.url()
      assert has_element?(view, "#mcp-claude", ~s(slow-henry "#{url}/mcp"))
      assert has_element?(view, "#mcp-claude", ~s(slow-henry-memory "#{url}/memory/mcp"))
      refute view |> element("#mcp") |> render() =~ "henry.lan"
    end

    {:ok, view, _html} = live(%{conn | host: "[fd00::1]", port: 4000}, ~p"/settings")
    assert has_element?(view, "#mcp-claude", ~s(slow-henry "http://[fd00::1]:4000/mcp"))
  end

  test "the index section counts chunks of another embedding profile", %{conn: conn} do
    source = Repo.insert!(%Source{source_type: :git_repo, name: "s", identifier: "file:///s.git"})

    for {key, profile} <- [{"a", Embedding.profile()}, {"b", "other"}, {"c", "other"}] do
      Repo.insert!(%Chunk{
        source_id: source.id,
        source_type: :git_repo,
        chunk_key: key,
        content_hash: key,
        content: key,
        context_breadcrumb: key,
        metadata: %{"path" => key},
        embedding: Pgvector.new(Embedding.embed(key)),
        embedding_profile: profile
      })
    end

    {:ok, view, _html} = live(conn, ~p"/settings")
    render_async(view)

    assert has_element?(view, "#index-coverage", "1 of 3 chunks")
    assert has_element?(view, "#index-coverage", "mix rn.reembed")
    assert has_element?(view, "#embedding-backend", "not run by this server")
  end
end
