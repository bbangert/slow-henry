defmodule RetrievalNode.GitHubTest do
  # async: false: the application env, and the data directory.
  use ExUnit.Case, async: false
  use RetrievalNode.SecretsCase

  alias RetrievalNode.{GitHub, Secrets}
  alias RetrievalNode.GitHub.Client

  defp config(config), do: Application.put_env(:retrieval_node, :github, config)
  defp connect!, do: :ok = Secrets.put(%{"github_access_token" => "app-token"})

  test "the connected App comes first, GITHUB_TOKEN otherwise" do
    config(client_id: "cid", token: " env-token\n")
    assert GitHub.credential() == {:env, "env-token"}

    connect!()
    assert GitHub.credential() == {:app, "app-token"}

    # Without its client id the App can't be used.
    config(token: "env-token")
    assert GitHub.credential() == {:env, "env-token"}
  end

  test "an App that can't get a token is no missing credential, and GITHUB_TOKEN helps out" do
    expired = %{"github_access_token_expires_at" => "1", "github_refresh_token" => "ref"}
    connect!()
    :ok = Secrets.put(expired)

    RetrievalNode.SecretsCase.github_unreachable()

    ExUnit.CaptureLog.capture_log(fn ->
      config(client_id: "cid")
      assert {:error, message} = GitHub.credential()
      assert message =~ "no valid token"
      assert Client.graphql("query", %{}) == {:error, {:github_access, message}}

      config(client_id: "cid", token: "env-token")
      assert GitHub.credential() == {:env, "env-token"}
    end)
  end

  test "without an App or a token nothing is set up, also when the secrets can't be read" do
    config([])
    File.mkdir_p!(Path.dirname(Secrets.path()))
    File.write!(Secrets.path(), "broken")
    assert GitHub.credential() == nil
    assert {:error, {:not_configured, _}} = Client.graphql("query", %{})
  end

  test "a blank token is none" do
    for config <- [[], [token: nil], [token: " "], [client_id: "cid"]] do
      config(config)
      assert GitHub.credential() == nil
      refute GitHub.env_token?()
    end
  end

  test "the GraphQL client uses the App, and says which credential was refused" do
    options = Application.fetch_env!(:retrieval_node, :github_req_options)
    Application.put_env(:retrieval_node, :github_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.put_env(:retrieval_node, :github_req_options, options) end)
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, Plug.Conn.get_req_header(conn, "authorization"))
      Plug.Conn.send_resp(conn, 401, "{}")
    end)

    config(client_id: "cid", token: "env-token")
    assert {:error, {:github_access, message}} = Client.graphql("q", %{})
    assert message =~ "GITHUB_TOKEN"
    assert_received ["Bearer env-token"]

    connect!()
    assert {:error, {:github_access, message}} = Client.graphql("q", %{})
    assert message =~ "GitHub App"
    refute message =~ "app-token"
    assert_received ["Bearer app-token"]
  end
end
