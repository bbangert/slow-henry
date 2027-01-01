defmodule RetrievalNode.Ingest.GitHub do
  @moduledoc """
  The pull requests of a GitHub repository, rendered as markdown.

  They are read from the repository's `pullRequests` connection rather than from
  GitHub's search, which returns at most 1,000 results, finds nothing (instead of
  failing) in a repository the token can't see, and doesn't follow a rename.

  A document is the title, who wrote it and when it was merged, the description,
  then the comments and the reviews that have a text. Left out of the discussion
  and of `reviewers`: bots, AI reviewers, comments hidden on GitHub, and the
  token owner's own reviews not submitted yet, which only they can see.

  Only `text` is scrubbed for secrets before it is indexed, so the other fields,
  which become chunk metadata, hold no free text: the title is only in `text`.
  """

  alias RetrievalNode.GitHub.Client

  # GitHub allows 100, but stops a query after 10 seconds.
  @page_sizes [25, 5, 1]

  @pull_requests """
  query($owner: String!, $name: String!, $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      items: pullRequests(states: MERGED, first: $first, after: $after,
                          orderBy: {field: UPDATED_AT, direction: DESC}) {
        pageInfo { hasNextPage endCursor }
        nodes {
          number title body url mergedAt updatedAt
          author { login __typename }
          comments(first: 100) { nodes { body isMinimized author { login __typename } } }
          reviews(first: 50) { nodes { body state isMinimized author { login __typename } } }
        }
      }
    }
  }
  """

  # AI reviewers that may come as an ordinary account, not as a "Bot". Lowercase.
  @ai_logins ~w(copilot copilot-pull-request-reviewer copilot-swe-agent coderabbitai
                gemini-code-assist sourcery-ai greptile-apps ellipsis-dev
                qodo-merge-pro devin-ai-integration cursor claude)

  @type pull_request :: %{
          number: pos_integer(),
          url: String.t(),
          merged_at: String.t(),
          updated_at: String.t(),
          author: String.t(),
          reviewers: [String.t()],
          text: String.t()
        }

  @doc """
  One page of the merged pull requests of `{owner, name}`, latest update first,
  after the cursor `after_cursor` (nil for the first page). Returns them with the
  next page's cursor, nil on the last one.
  """
  @spec merged_pull_requests({String.t(), String.t()}, String.t() | nil) ::
          {:ok, [pull_request()], String.t() | nil} | Client.failure()
  def merged_pull_requests(repo, after_cursor) do
    with {:ok, nodes, next} <- page(@pull_requests, repo, after_cursor, @page_sizes),
         do: {:ok, Enum.map(nodes, &pull_request(repo, &1)), next}
  end

  defp page(query, {owner, name} = repo, after_cursor, [first | smaller]) do
    variables = %{owner: owner, name: name, first: first, after: after_cursor}

    case Client.graphql(query, variables) do
      {:ok, %{"repository" => %{"items" => %{"nodes" => nodes, "pageInfo" => info}}}} ->
        next = if info["hasNextPage"], do: info["endCursor"]

        # Following it would read this page for ever.
        if next && next == after_cursor,
          do: {:error, :invalid_cursor},
          else: {:ok, Enum.reject(nodes, &is_nil/1), next}

      {:ok, _no_repository} ->
        {:error, {:github_access, "GitHub returned nothing for #{owner}/#{name}"}}

      {:error, :too_costly} when smaller != [] ->
        page(query, repo, after_cursor, smaller)

      failure ->
        failure
    end
  end

  defp pull_request(repo, node) do
    %{
      number: node["number"],
      url: node["url"],
      merged_at: node["mergedAt"],
      updated_at: node["updatedAt"],
      author: login(node["author"]),
      reviewers: reviewers(node),
      text: render(repo, node)
    }
  end

  # Everyone who reviewed, also without a comment, except the author.
  defp reviewers(node) do
    for(review <- discussion(node, "reviews"), review["author"], do: login(review["author"]))
    |> Enum.uniq()
    |> List.delete(login(node["author"]))
  end

  defp render({owner, name}, node) do
    header =
      "# #{node["title"]}\n\n" <>
        "Pull request ##{node["number"]} in #{owner}/#{name} by @#{login(node["author"])}, " <>
        "merged #{String.slice(node["mergedAt"] || "", 0, 10)}"

    sections = [
      header,
      text(node["body"]),
      section("Comments", discussion(node, "comments"), &"@#{login(&1["author"])}"),
      section(
        "Reviews",
        discussion(node, "reviews"),
        &"@#{login(&1["author"])} (#{&1["state"] |> String.downcase() |> String.replace("_", " ")})"
      )
    ]

    (sections |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")) <> "\n"
  end

  defp section(title, items, who) do
    case for item <- items, (body = text(item["body"])) != "", do: "**#{who.(item)}:** #{body}" do
      [] -> nil
      entries -> Enum.join(["## #{title}" | entries], "\n\n")
    end
  end

  defp discussion(node, key) do
    Enum.reject(get_in(node, [key, "nodes"]) || [], fn item ->
      is_nil(item) or item["isMinimized"] == true or item["state"] == "PENDING" or
        bot?(item["author"])
    end)
  end

  defp bot?(%{"__typename" => "Bot"}), do: true

  defp bot?(%{"login" => login}),
    do: String.ends_with?(login, "[bot]") or String.downcase(login) in @ai_logins

  defp bot?(_deleted_account), do: false

  # GitHub shows a deleted account as "ghost".
  defp login(%{"login" => login}), do: login
  defp login(_), do: "ghost"

  # Text typed on github.com has Windows line endings.
  defp text(nil), do: ""
  defp text(body), do: body |> String.replace("\r\n", "\n") |> String.trim()
end
