defmodule RetrievalNode.Jira.Credentials do
  @moduledoc """
  Jira Cloud credentials: where the API is, an Atlassian account's email and an
  API token, sent as HTTP Basic auth.

  They come from the environment (`config/runtime.exs`), else from `Secrets`:

      config :retrieval_node, :jira,
        base_url: "https://you.atlassian.net",  # JIRA_BASE_URL
        email: "you@example.com",               # JIRA_EMAIL
        api_token: "..."                        # JIRA_API_TOKEN

  Each is used as a set, never mixed: an incomplete environment doesn't lend its
  token to a stored site.

  A token *with scopes* only works through Atlassian's gateway, so `base_url` is
  then `https://api.atlassian.com/ex/jira/<cloudId>` and `site_url` the site,
  for links to issues (`RetrievalNode.Ingest.Jira.connect/3` works this out).
  """

  alias RetrievalNode.Secrets

  @gateway "https://api.atlassian.com/"

  @vars [base_url: "JIRA_BASE_URL", email: "JIRA_EMAIL", api_token: "JIRA_API_TOKEN"]
  @secrets %{
    base_url: "jira_base_url",
    email: "jira_email",
    api_token: "jira_api_token",
    site_url: "jira_site_url"
  }

  @derive {Inspect, except: [:api_token]}
  defstruct [:base_url, :email, :api_token, :site_url]

  @type t :: %__MODULE__{
          base_url: String.t(),
          email: String.t(),
          api_token: String.t(),
          site_url: String.t() | nil
        }

  @doc """
  The credentials in use. Without any, the variables that would provide them. An
  unusable secrets file is an error of its own, not missing credentials.
  """
  @spec get() ::
          {:ok, t()} | {:error, {:not_configured, [String.t()]} | {:secrets, Secrets.reason()}}
  def get, do: with({:ok, _source, credentials} <- load(), do: {:ok, credentials})

  @doc """
  Where the credentials in use come from; nil when there are none to use, which
  `get/0` explains.
  """
  @spec source() :: :env | :secrets | nil
  def source do
    case load() do
      {:ok, source, _credentials} -> source
      {:error, _reason} -> nil
    end
  end

  @doc "Stores credentials that `RetrievalNode.Ingest.Jira.connect/3` accepted."
  @spec store(t()) :: :ok | {:error, Secrets.reason()}
  def store(%__MODULE__{} = credentials) do
    Secrets.put(Map.new(@secrets, fn {key, name} -> {name, Map.fetch!(credentials, key)} end))
  end

  @doc "Forgets the stored credentials. Those of the environment stay."
  @spec forget() :: :ok | {:error, Secrets.reason()}
  def forget, do: Secrets.put(Map.new(@secrets, fn {_key, name} -> {name, nil} end))

  @doc """
  The site's URL from what was typed: `you`, `you.atlassian.net` or the address of
  any of its pages. Only Atlassian's own domain is accepted, because the server
  sends requests there on behalf of whoever can open the settings page.
  """
  @spec normalize_site(String.t()) :: {:ok, String.t()} | :error
  def normalize_site(input) do
    host =
      input
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r{\Ahttps?://}, "")
      |> String.replace(~r{[/?#].*\z}s, "")
      |> String.replace_suffix(".atlassian.net", "")

    if host =~ ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?\z/,
      do: {:ok, "https://#{host}.atlassian.net"},
      else: :error
  end

  @doc "The site that shows issues to people; nil when only the gateway is known."
  @spec site_url(t()) :: String.t() | nil
  def site_url(%__MODULE__{site_url: site}) when is_binary(site), do: site
  def site_url(%__MODULE__{base_url: @gateway <> _}), do: nil
  def site_url(%__MODULE__{base_url: base_url}), do: base_url

  defp load do
    env = struct!(__MODULE__, Application.get_env(:retrieval_node, :jira, []))

    case missing_vars(env) do
      [] -> {:ok, :env, env}
      missing -> load_stored(missing)
    end
  end

  defp load_stored(missing_env_vars) do
    case Secrets.take(Map.values(@secrets)) do
      {:ok, secrets} ->
        fields = Map.new(@secrets, fn {key, name} -> {key, secrets[name]} end)
        stored = struct!(__MODULE__, fields)

        if missing_vars(stored) == [],
          do: {:ok, :secrets, stored},
          else: {:error, {:not_configured, missing_env_vars}}

      {:error, reason} ->
        {:error, {:secrets, reason}}
    end
  end

  defp missing_vars(credentials),
    do: for({key, var} <- @vars, Map.fetch!(credentials, key) in [nil, ""], do: var)
end
