defmodule RetrievalNode.MCP.Tools.ListReleases do
  @moduledoc """
  List the GitHub releases indexed for a repo, latest published first, pre-releases
  included. With `pr`, only those that list that pull request: "which release has #123?".

  Returns `{repo, releases, truncated}`. Each of the `releases` is `{id, release, url,
  published_at, author, prerelease}`, where `release` is the tag. Its title, its notes and
  the pull requests and commits it has are in its text: pass `id` and `repo` to
  `get_document`. `truncated` tells that there are more than `limit`. A tag that looks like
  a secret is `[REDACTED]`, and its `url` is null.

  Only repos set up to index releases have any, as of the last sync. An empty list for a
  `pr` doesn't prove that it wasn't released: a release lists at most 300 pull requests,
  and some have no list.
  """
  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias RetrievalNode.Ingest
  alias RetrievalNode.MCP.Args

  @default_limit 30
  @max_limit 500

  schema do
    field(:repo, :string, required: true, description: "Repo slug (see list_repos)")
    field(:pr, :integer, description: "A pull request's number: only the releases that list it")

    field(:limit, :integer,
      description: "How many to return, 1 to #{@max_limit} (default #{@default_limit})"
    )
  end

  @impl true
  def execute(%{repo: repo} = params, frame) do
    pr = Map.get(params, :pr)
    limit = Map.get(params, :limit) || @default_limit

    with :ok <- Args.text(:repo, repo),
         :ok <- pull_request(pr),
         :ok <- limit(limit),
         {:ok, listed} <- Ingest.releases(repo, pr, limit) do
      {:reply, Response.json(Response.tool(), Map.put(listed, :repo, repo)), frame}
    else
      {:error, reason} -> {:reply, Response.error(Response.tool(), format_error(reason)), frame}
    end
  end

  defp pull_request(nil), do: :ok
  defp pull_request(pr) when is_integer(pr) and pr > 0, do: :ok
  defp pull_request(_pr), do: {:error, "pr must be a pull request's number"}

  defp limit(limit) when limit in 1..@max_limit, do: :ok
  defp limit(_limit), do: {:error, "limit must be a number from 1 to #{@max_limit}"}

  defp format_error(:repo_not_found), do: "repo not found (see list_repos)"
  defp format_error(message) when is_binary(message), do: message
end
