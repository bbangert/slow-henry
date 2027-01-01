defmodule RetrievalNode.Ingest.JiraConnectTest do
  use RetrievalNode.SecretsCase, async: false

  alias RetrievalNode.Ingest.Jira
  alias RetrievalNode.Jira.Credentials

  @basic "Basic " <> Base.encode64("you@example.com:s3cret")
  @myself "/rest/api/3/myself"
  @tenant_info "/_edge/tenant_info"
  @gateway "/ex/jira/c1d-2/rest/api/3/myself"

  setup do
    previous = Application.fetch_env!(:retrieval_node, :jira_req_options)
    Application.put_env(:retrieval_node, :jira_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.put_env(:retrieval_node, :jira_req_options, previous) end)
  end

  defp connect(site \\ "you.atlassian.net"),
    do: Jira.connect(site, "you@example.com", "s3cret")

  # `answers`: {host, path} => {status, body}. Anything else is a 404.
  defp stub(answers) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      request = {conn.host, conn.request_path}
      send(test, {:request, request, Plug.Conn.get_req_header(conn, "authorization")})
      {status, body} = Map.get(answers, request, {404, %{}})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp credentials do
    {:ok, credentials} = Credentials.get()
    credentials
  end

  test "a token without scopes works on the site" do
    stub(%{{"you.atlassian.net", @myself} => {200, %{"displayName" => "You"}}})

    assert connect() ==
             {:ok, "You",
              %Credentials{
                base_url: "https://you.atlassian.net",
                email: "you@example.com",
                api_token: "s3cret"
              }}

    assert_received {:request, {"you.atlassian.net", @myself}, [@basic]}
    refute_received {:request, _, _}
  end

  test "a token with scopes is switched to the gateway, and its issues still link to the site" do
    stub(%{
      {"you.atlassian.net", @myself} => {401, %{}},
      {"you.atlassian.net", @tenant_info} => {200, %{"cloudId" => "c1d-2"}},
      {"api.atlassian.com", @gateway} => {200, %{"displayName" => "You"}},
      {"api.atlassian.com", "/ex/jira/c1d-2/rest/api/3/search/jql"} =>
        {200, %{"issues" => [%{"key" => "ENG-1", "fields" => %{}}]}}
    })

    assert {:ok, "You", connected} = connect()
    assert connected.base_url == "https://api.atlassian.com/ex/jira/c1d-2"
    assert connected.site_url == "https://you.atlassian.net"

    # The cloud id is public: the token isn't sent for it.
    assert_received {:request, {"you.atlassian.net", @tenant_info}, []}
    assert_received {:request, {"api.atlassian.com", @gateway}, [@basic]}

    :ok = Credentials.store(connected)
    assert {:ok, [issue], nil} = Jira.fetch_resolved_page(credentials(), "ENG", nil, nil)
    assert issue.metadata["url"] == "https://you.atlassian.net/browse/ENG-1"
  end

  test "refused by both: the gateway's explanation" do
    stub(%{
      {"you.atlassian.net", @myself} => {401, %{"message" => "site"}},
      {"you.atlassian.net", @tenant_info} => {200, %{"cloudId" => "c1d-2"}},
      {"api.atlassian.com", @gateway} =>
        {401, %{"code" => 401, "message" => "Unauthorized; scope does not match"}}
    })

    assert connect() ==
             {:error, {:unauthorized, 401, "Unauthorized; scope does not match"}}
  end

  test "refused, and no usable cloud id: the site's explanation" do
    for tenant <- [{404, %{}}, {302, %{}}, {200, %{}}, {200, %{"cloudId" => "../../x"}}] do
      stub(%{
        {"you.atlassian.net", @myself} => {403, %{"errorMessages" => ["No access"]}},
        {"you.atlassian.net", @tenant_info} => tenant
      })

      assert connect() == {:error, {:unauthorized, 403, "No access"}}
      refute_received {:request, {"api.atlassian.com", _}, _}
    end
  end

  test "refused, and the gateway doesn't know the site: the site's explanation" do
    stub(%{
      {"you.atlassian.net", @myself} => {401, %{"message" => "site"}},
      {"you.atlassian.net", @tenant_info} => {200, %{"cloudId" => "c1d-2"}}
    })

    assert connect() == {:error, {:unauthorized, 401, "site"}}
  end

  # A good token with scopes gets the same refusal from the site.
  test "refused, and Atlassian fails to say more: not the token's fault" do
    for status <- [429, 500, 503], failing <- [:tenant_info, :gateway] do
      tenant = if failing == :tenant_info, do: {status, %{}}, else: {200, %{"cloudId" => "c1d-2"}}

      stub(%{
        {"you.atlassian.net", @myself} => {401, %{}},
        {"you.atlassian.net", @tenant_info} => tenant,
        {"api.atlassian.com", @gateway} => {status, %{}}
      })

      assert connect() == {:error, {:jira_http, status}}
    end

    Req.Test.stub(__MODULE__, fn
      %{request_path: @myself} = conn -> Plug.Conn.send_resp(conn, 401, "")
      conn -> Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, %Req.TransportError{reason: :timeout}} = connect()
  end

  test "nothing is sent anywhere but to atlassian.net" do
    stub(%{})

    for site <- ["http://localhost:4000", "169.254.169.254", "jira.example.com", ""] do
      assert connect(site) == {:error, :invalid_site}
    end

    refute_received {:request, _, _}
  end

  test "an explanation in another shape is left out" do
    stub(%{{"you.atlassian.net", @myself} => {401, %{"errorMessages" => []}}})
    assert connect() == {:error, {:unauthorized, 401, nil}}
  end

  test "a site that isn't there, or doesn't answer like Jira" do
    stub(%{})
    assert connect() == {:error, {:jira_http, 404}}

    stub(%{{"you.atlassian.net", @myself} => {200, %{"other" => 1}}})
    assert connect() == {:error, :invalid_response}
  end

  test "a redirect isn't followed" do
    Req.Test.stub(__MODULE__, fn conn ->
      refute conn.host == "elsewhere.test"

      conn
      |> Plug.Conn.put_resp_header("location", "https://elsewhere.test/")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert connect() == {:error, {:jira_http, 302}}
  end

  test "a body that isn't the JSON it claims to be is not returned" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, "private text")
    end)

    assert connect() == {:error, :invalid_response}

    :ok = Credentials.store(%Credentials{base_url: "https://a.test", email: "e", api_token: "t"})
    assert Jira.fetch_resolved_page(credentials(), "ENG", nil, nil) == {:error, :invalid_response}
  end

  test "no answer at all" do
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    assert {:error, %Req.TransportError{reason: :timeout}} = connect()
  end
end
