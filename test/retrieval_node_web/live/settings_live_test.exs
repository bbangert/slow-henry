defmodule RetrievalNodeWeb.SettingsLiveTest do
  # async: false: the application env, and the data directory.
  use RetrievalNodeWeb.ConnCase, async: false
  use RetrievalNode.SecretsCase

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias RetrievalNode.{Embedding, Repo, Secrets}
  alias RetrievalNode.Jira.Credentials
  alias RetrievalNode.Retrieval.{Chunk, Source}

  @env [base_url: "https://u:envpass@env.atlassian.net", email: "e@x.com", api_token: "env-t0ken"]
  @form ~s(form[phx-submit="save_jira"])
  @typed %{"site" => "you.atlassian.net", "email" => "you@example.com", "api_token" => "s3cret"}

  setup do
    put_env(:settings_writable, true)
    put_env(:jira_req_options, plug: {Req.Test, __MODULE__})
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
    assert has_element?(view, "#google", "GOOGLE_CLIENT_SECRET, GOOGLE_REFRESH_TOKEN")
    assert status(view, "github") == "public repositories only"

    put_env(:google, client_id: "cid", client_secret: "g-s3cret", refresh_token: "g-t0ken")
    put_env(:github, token: "gh-t0ken")
    {:ok, view, html} = live(conn, ~p"/settings")

    assert status(view, "google") == "connected by the environment"
    assert status(view, "github") == "token set"
    for secret <- ~w(g-s3cret g-t0ken gh-t0ken), do: refute(html =~ secret)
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
