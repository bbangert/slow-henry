defmodule RetrievalNode.Ingest.CredentialsTest do
  # Rewrites the :jira/:drive/:google application env and credential variables.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Ingest.Drive
  alias RetrievalNode.Ingest.Workers.{DriveSync, JiraSync}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}
  alias RetrievalNode.Secrets

  @google [client_id: "cid", client_secret: "csecret", refresh_token: "rtok"]
  @env_keys [:jira, :drive, :google, :drive_req_options, :google_req_options]

  setup do
    previous = Enum.map(@env_keys, &{&1, Application.fetch_env(:retrieval_node, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:retrieval_node, key, value)
        {key, :error} -> Application.delete_env(:retrieval_node, key)
      end)

      OAuth.invalidate()
    end)
  end

  describe "a sync without credentials" do
    test "is cancelled, names the variables and does not look synced" do
      Application.delete_env(:retrieval_node, :jira)
      Application.delete_env(:retrieval_node, :drive)
      Application.delete_env(:retrieval_node, :google)

      for {worker, type, identifier, var} <- [
            {JiraSync, :jira_project, "ENG", "JIRA_API_TOKEN"},
            {DriveSync, :drive_folder, "drive:me", "GOOGLE_REFRESH_TOKEN"}
          ] do
        source =
          Repo.insert!(%Source{
            source_type: type,
            name: identifier,
            identifier: identifier,
            config: %{"my_drive" => true}
          })

        log =
          capture_log(fn ->
            assert {:cancel, {:not_configured, vars}} =
                     perform_job(worker, %{"source_id" => source.id})

            assert var in vars
          end)

        assert log =~ var
        assert %{last_synced_at: nil} = Repo.get_by!(SyncState, source_id: source.id)
      end
    end
  end

  describe "Drive auth with a refresh token" do
    setup do
      Application.put_env(:retrieval_node, :google, @google)
      Application.put_env(:retrieval_node, :google_req_options, plug: {Req.Test, __MODULE__})
      Application.put_env(:retrieval_node, :drive_req_options, plug: {Req.Test, __MODULE__})
      OAuth.invalidate()
    end

    # The token endpoint hands out tok-1, tok-2, ...; Drive accepts `valid` only.
    defp stub_google(valid) do
      test = self()
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn
        %{request_path: "/token"} = conn ->
          :counters.add(counter, 1, 1)
          token = "tok-#{:counters.get(counter, 1)}"
          Req.Test.json(conn, %{"access_token" => token, "expires_in" => 3600})

        conn ->
          ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
          send(test, {:drive_request, token})

          if token == valid,
            do: Req.Test.json(conn, %{"startPageToken" => "page-1"}),
            else: Plug.Conn.send_resp(conn, 401, "expired")
      end)

      allow_owner()
    end

    # The token owner isn't started by the test, so it needs the stubs shared.
    defp allow_owner, do: :ok = Req.Test.allow(__MODULE__, self(), Process.whereis(OAuth))

    test "wins over the static token and retries once with a new one after a 401" do
      stub_google("tok-2")

      assert {:ok, "page-1"} = Drive.start_page_token()
      assert_received {:drive_request, "tok-1"}
      assert_received {:drive_request, "tok-2"}
      refute_received {:drive_request, _}
    end

    test "gives up after that one retry" do
      stub_google("never")

      assert {:error, {:drive_http, 401, _}} = Drive.start_page_token()
      assert_received {:drive_request, "tok-1"}
      assert_received {:drive_request, "tok-2"}
      refute_received {:drive_request, _}
    end

    test "a refused refresh token fails the call without reaching Drive" do
      Req.Test.stub(__MODULE__, fn %{request_path: "/token"} = conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_grant"})
      end)

      allow_owner()

      assert {:error, {:google_oauth, 400, "invalid_grant"}} = Drive.start_page_token()
    end

    test "no token for a reason of Google's own is told from Drive refusing a Doc" do
      answers = [
        &Req.Test.json(&1, %{"unexpected" => true}),
        &Req.Test.transport_error(&1, :econnrefused)
      ]

      for answer <- answers do
        Req.Test.stub(__MODULE__, answer)
        allow_owner()
        OAuth.invalidate()
        assert {:error, {:google_token, _} = reason} = Drive.start_page_token()
        assert Drive.unauthorized?(reason)
        refute Drive.refused?(reason)
      end
    end

    test "one stored by the settings page is used without a restart" do
      Application.put_env(:retrieval_node, :google, Keyword.delete(@google, :refresh_token))
      Application.put_env(:retrieval_node, :drive, [])
      on_exit(fn -> File.rm_rf!(Secrets.path()) end)
      stub_google("tok-1")
      assert {:error, {:not_configured, ["GOOGLE_REFRESH_TOKEN"]}} = Drive.start_page_token()

      :ok = Secrets.put(%{"google_refresh_token" => "stored"})
      assert {:ok, "page-1"} = Drive.start_page_token()

      # Replaced by hand: the token of the one before isn't used any longer.
      account = Drive.account()
      :ok = Secrets.put(%{"google_refresh_token" => "another"})
      assert Drive.account() != account
      assert {:error, {:drive_http, 401, _}} = Drive.start_page_token()
      assert_received {:drive_request, "tok-2"}

      # Its own error, and one that stops a sync instead of passing over a document,
      # or using the static token, which may be another account's.
      File.write!(Secrets.path(), "broken")
      Application.put_env(:retrieval_node, :drive, access_token: "static")
      assert Drive.account() == nil
      assert {:error, {:secrets, :unreadable} = reason} = Drive.start_page_token()
      assert Drive.unauthorized?(reason)
    end

    test "an incomplete client falls back to the static token, which is not retried" do
      Application.put_env(:retrieval_node, :google, client_id: "cid")
      stub_google("never")

      assert {:error, {:drive_http, 401, _}} = Drive.start_page_token()
      assert_received {:drive_request, "test-token"}
      refute_received {:drive_request, _}
    end
  end

  describe "config/runtime.exs" do
    @vars ~w(JIRA_BASE_URL JIRA_EMAIL JIRA_API_TOKEN GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET
             GOOGLE_REFRESH_TOKEN DRIVE_ACCESS_TOKEN GITHUB_TOKEN GITHUB_CLIENT_ID DATA_DIR
             SETTINGS_WRITABLE SOURCES_FILE)

    setup do
      previous = Map.new(@vars, &{&1, System.get_env(&1)})
      on_exit(fn -> restore_env(previous) end)
    end

    # nil unsets the variable.
    defp restore_env(vars) do
      Enum.each(vars, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end

    defp runtime_config(value_for) do
      restore_env(Map.new(@vars, &{&1, value_for.(&1)}))

      "config/runtime.exs"
      |> Config.Reader.read!(env: :dev)
      |> Keyword.get(:retrieval_node, [])
      |> Keyword.take([
        :jira,
        :google,
        :drive,
        :github,
        :data_dir,
        :settings_writable,
        :sources_watch
      ])
    end

    test "blank variables behave like unset ones" do
      for blank <- [nil, "", "  "] do
        assert runtime_config(fn _ -> blank end) == []
      end
    end

    test "maps every variable" do
      config = runtime_config(& &1)

      assert config[:jira] == [
               base_url: "JIRA_BASE_URL",
               email: "JIRA_EMAIL",
               api_token: "JIRA_API_TOKEN"
             ]

      assert config[:google] == [
               client_id: "GOOGLE_CLIENT_ID",
               client_secret: "GOOGLE_CLIENT_SECRET",
               refresh_token: "GOOGLE_REFRESH_TOKEN"
             ]

      assert config[:drive] == [access_token: "DRIVE_ACCESS_TOKEN"]
      assert config[:github] == [token: "GITHUB_TOKEN", client_id: "GITHUB_CLIENT_ID"]
      assert config[:data_dir] == "DATA_DIR"
      assert config[:sources_watch] == "SOURCES_FILE"
    end

    test "the settings can only be changed after `true`" do
      for {values, writable} <- [
            {["true", "TRUE", " true "], true},
            {[nil, "", "  ", "false", "0", "1", "no", "yes?", "enabled"], nil}
          ],
          value <- values do
        config = runtime_config(&if(&1 == "SETTINGS_WRITABLE", do: value))
        assert config[:settings_writable] == writable, "for #{inspect(value)}"
      end
    end

    test "a release keeps its data in /var/lib/retrieval_node unless told otherwise" do
      prod = %{"DATABASE_URL" => "ecto://u:p@h/d", "SECRET_KEY_BASE" => "s", "DATA_DIR" => " "}
      previous = Map.new(prod, fn {name, _} -> {name, System.get_env(name)} end)
      on_exit(fn -> restore_env(previous) end)
      restore_env(prod)

      config = Config.Reader.read!("config/runtime.exs", env: :prod)
      assert config[:retrieval_node][:data_dir] == "/var/lib/retrieval_node"
    end

    # A partial setup keeps what was given, so the refused sync names only the
    # variables that are really missing.
    test "one missing variable drops only its own key" do
      groups = [
        jira: [base_url: "JIRA_BASE_URL", email: "JIRA_EMAIL", api_token: "JIRA_API_TOKEN"],
        google: [
          client_id: "GOOGLE_CLIENT_ID",
          client_secret: "GOOGLE_CLIENT_SECRET",
          refresh_token: "GOOGLE_REFRESH_TOKEN"
        ]
      ]

      for {group, pairs} <- groups, {key, missing} <- pairs do
        config = runtime_config(&if(&1 == missing, do: "", else: &1))
        assert config[group] == Keyword.delete(pairs, key)
      end
    end
  end
end
