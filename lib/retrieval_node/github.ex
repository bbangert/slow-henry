defmodule RetrievalNode.GitHub do
  @moduledoc """
  The GitHub token the app uses: that of the GitHub App connected on the settings
  page (`RetrievalNode.GitHub.App`), else `GITHUB_TOKEN` (`config/runtime.exs`):

      config :retrieval_node, :github, token: "..."

  The latter is static (a personal access token): one GitHub refuses stays refused
  until the operator changes it and restarts the server. It is also used while the
  App has no valid token: GitHub can't be reached to refresh it, or refused to.
  """

  alias RetrievalNode.GitHub.App

  @doc """
  The token to use and where it comes from. nil when none is set up, and an error,
  which says why, when there is only an App without a valid token now.
  """
  @spec credential() :: {:app | :env, String.t()} | {:error, String.t()} | nil
  def credential do
    case {App.token(), env_token()} do
      {{:ok, token}, _} -> {:app, token}
      {_, token} when is_binary(token) -> {:env, token}
      {nil, nil} -> nil
      {{:error, reason}, nil} -> {:error, unavailable(reason)}
    end
  end

  defp unavailable(reason) do
    "the GitHub App has no valid token now (#{inspect(reason)}); " <>
      "the settings page shows whether it has to be connected again"
  end

  @doc "Whether the environment has a token."
  @spec env_token?() :: boolean()
  def env_token?, do: env_token() != nil

  defp env_token do
    token = :retrieval_node |> Application.get_env(:github, []) |> Keyword.get(:token)
    if is_binary(token) and String.trim(token) != "", do: String.trim(token)
  end

  @doc "Whether `url` is an HTTPS URL on github.com, the only host the token is for."
  @spec https_url?(String.t()) :: boolean()
  def https_url?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host}} when is_binary(host) ->
        String.downcase(host) == "github.com"

      _ ->
        false
    end
  end

  @repo_url ~r{\A(?:(?:https?|ssh|git)://(?:[^/@?#\\\s]*@)?github\.com(?::\d+)?/|git@github\.com:)([\w.-]+)/([\w.-]+?)(?:\.git)?/?\z}i

  @doc "The `{owner, name}` of a github.com clone URL, or nil for any other."
  @spec repo(String.t()) :: {String.t(), String.t()} | nil
  def repo(url) do
    case Regex.run(@repo_url, url) do
      [_, owner, name] -> {owner, name}
      _ -> nil
    end
  end
end
