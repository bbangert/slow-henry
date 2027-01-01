defmodule RetrievalNode.GitHub do
  @moduledoc """
  The GitHub token the app uses, from `GITHUB_TOKEN` (`config/runtime.exs`):

      config :retrieval_node, :github, token: "..."

  It is a static token (a personal access token), so there is nothing to
  refresh, cache or invalidate, and no process owns it: every use reads the
  configuration. A token GitHub refuses stays refused until the operator
  changes it and restarts the server.

  Tokens of a GitHub App's device flow are not supported: each refresh replaces
  the refresh token, so they need somewhere durable to keep it.
  """

  @doc "The configured token, or nil."
  @spec token() :: String.t() | nil
  def token do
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
