defmodule RetrievalNode.Jira.CredentialsTest do
  use RetrievalNode.SecretsCase, async: false

  alias RetrievalNode.Jira.Credentials
  alias RetrievalNode.Secrets

  @stored %Credentials{
    base_url: "https://api.atlassian.com/ex/jira/c1d",
    email: "stored@example.com",
    api_token: "stored-token",
    site_url: "https://stored.atlassian.net"
  }
  @env [base_url: "https://env.atlassian.net", email: "env@example.com", api_token: "env-token"]

  defp put_env(config), do: Application.put_env(:retrieval_node, :jira, config)

  test "without any, names every variable" do
    assert Credentials.source() == nil

    assert Credentials.get() ==
             {:error, {:not_configured, ~w(JIRA_BASE_URL JIRA_EMAIL JIRA_API_TOKEN)}}
  end

  test "stored ones are used, and forgotten" do
    assert :ok = Credentials.store(@stored)
    assert Credentials.source() == :secrets
    assert Credentials.get() == {:ok, @stored}

    :ok = Secrets.put(%{"unrelated" => "x"})
    assert :ok = Credentials.forget()
    assert Credentials.source() == nil
    assert File.read!(Secrets.path()) =~ "unrelated"
    refute File.read!(Secrets.path()) =~ "jira"
  end

  test "storing replaces the whole set" do
    :ok = Credentials.store(@stored)
    plain = %Credentials{base_url: "https://b.atlassian.net", email: "b@x.com", api_token: "t"}
    :ok = Credentials.store(plain)

    assert Credentials.get() == {:ok, plain}
  end

  test "a complete environment wins over stored ones" do
    :ok = Credentials.store(@stored)
    put_env(@env)

    assert Credentials.source() == :env
    assert Credentials.get() == {:ok, struct!(Credentials, @env)}
  end

  test "an incomplete environment is never completed from the stored ones" do
    for {key, var} <- [
          base_url: "JIRA_BASE_URL",
          email: "JIRA_EMAIL",
          api_token: "JIRA_API_TOKEN"
        ] do
      put_env(Keyword.delete(@env, key))
      :ok = Credentials.forget()
      assert Credentials.get() == {:error, {:not_configured, [var]}}

      :ok = Credentials.store(@stored)
      assert Credentials.get() == {:ok, @stored}
    end
  end

  test "an incomplete stored set isn't used" do
    :ok = Secrets.put(%{"jira_email" => "a@x.com", "jira_api_token" => "t"})
    assert Credentials.source() == nil
  end

  test "an unusable secrets file isn't reported as missing credentials" do
    :ok = Credentials.store(@stored)
    File.write!(Secrets.path(), "broken")

    assert Credentials.get() == {:error, {:secrets, :unreadable}}
    assert Credentials.source() == nil

    put_env(@env)
    assert Credentials.source() == :env
  end

  test "normalize_site/1 accepts a site's name, host or any page" do
    for input <- [
          "you",
          " You.atlassian.net ",
          "https://you.atlassian.net/",
          "http://you.atlassian.net/browse/ENG-1?focused=1#comment",
          "you.atlassian.net/jira"
        ] do
      assert Credentials.normalize_site(input) == {:ok, "https://you.atlassian.net"}
    end
  end

  test "normalize_site/1 accepts no other host" do
    for input <- [
          "",
          "   ",
          "https://",
          "https://localhost:4000",
          "169.254.169.254",
          "https://jira.example.com",
          "https://api.atlassian.com/ex/jira/c1d",
          "a.b.atlassian.net",
          "evil.com#.atlassian.net",
          "evil.com/.atlassian.net",
          "evil.com\\.atlassian.net",
          "user:pass@you.atlassian.net",
          "you.atlassian.net.evil.com",
          "you.atlassian.net:8443",
          "ftp://you.atlassian.net",
          "you\nevil"
        ] do
      assert Credentials.normalize_site(input) == :error, "accepted #{inspect(input)}"
    end

    # A bare word is always a name under atlassian.net, never a host of its own.
    assert Credentials.normalize_site("localhost") == {:ok, "https://localhost.atlassian.net"}
  end

  test "site_url/1 is where people read issues, unknown for a bare gateway" do
    assert Credentials.site_url(@stored) == "https://stored.atlassian.net"
    assert Credentials.site_url(%{@stored | site_url: nil}) == nil
    assert Credentials.site_url(struct!(Credentials, @env)) == "https://env.atlassian.net"
  end

  test "inspecting credentials hides the token" do
    refute inspect(@stored) =~ "stored-token"
  end
end
