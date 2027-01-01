defmodule RetrievalNode.Ingest.GitHub do
  @moduledoc """
  The pull requests of a GitHub repository, rendered as markdown.

  They are read from the repository's `pullRequests` connection rather than from
  GitHub's search, which returns at most 1,000 results, finds nothing (instead of
  failing) in a repository the token can't see, and doesn't follow a rename.

  A document is the title, who wrote it and when it was merged, the description,
  then the comments and the reviews that have a text, as long as the whole stays
  within 256 KB: anyone can comment on a public repository, and an oversized document
  would not be indexed at all. The description is never cut. The comments on lines of
  the diff are not read. What people wrote is not escaped, so a text can imitate a
  review; `reviewers` is what GitHub says.

  Left out of the discussion and of `reviewers`: bots, AI reviewers, comments hidden
  on GitHub, and the token owner's own reviews not submitted yet, which only they can
  see.

  Only `text` is scrubbed for secrets before it is indexed, so the other fields,
  which become chunk metadata, hold no free text: the title is only in `text`.
  """

  alias RetrievalNode.GitHub.Client

  # What is read of each pull request.
  @comments 100
  @reviews 50
  # {pull requests, comments, reviews} per request. GitHub allows 100 of each, but
  # stops a query after 10 seconds: then the next, smaller, size is tried. With the
  # last one, the rest of the discussion takes more requests (`complete/3`).
  @page_sizes [
    {25, @comments, @reviews},
    {5, @comments, @reviews},
    {1, @comments, @reviews},
    {1, 10, 10}
  ]
  @orders %{
    updated: %{field: "UPDATED_AT", direction: "DESC"},
    created: %{field: "CREATED_AT", direction: "ASC"}
  }
  # As much as `RepoSync` indexes of a file.
  @max_bytes 256 * 1024
  # What a document has besides its introduction and its entries.
  @headings "\n\n## Comments\n\n## Reviews\n"

  @pull_requests """
  query($owner: String!, $name: String!, $order: IssueOrder!, $after: String,
        $first: Int!, $comments: Int!, $reviews: Int!,
        $commentsAfter: String, $reviewsAfter: String) {
    repository(owner: $owner, name: $name) {
      items: pullRequests(states: MERGED, first: $first, after: $after,
                          orderBy: $order) {
        pageInfo { hasNextPage endCursor }
        nodes {
          number title body url mergedAt updatedAt
          author { login __typename }
          comments(first: $comments, after: $commentsAfter) {
            pageInfo { hasNextPage endCursor }
            nodes { body isMinimized author { login __typename } }
          }
          reviews(first: $reviews, after: $reviewsAfter) {
            pageInfo { hasNextPage endCursor }
            nodes { body state isMinimized author { login __typename } }
          }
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
  One page of the merged pull requests of `{owner, name}`, after the cursor
  `after_cursor` (nil for the first page): latest update first, or in the order they
  were `:created`. Returns them with the next page's cursor, nil on the last one.
  """
  @spec merged_pull_requests({String.t(), String.t()}, :updated | :created, String.t() | nil) ::
          {:ok, [pull_request()], String.t() | nil} | Client.failure()
  def merged_pull_requests({owner, name} = repo, order, after_cursor) do
    variables = %{owner: owner, name: name, order: @orders[order], after: after_cursor}

    with {:ok, nodes, next} <- page(@pull_requests, variables, @page_sizes),
         do: {:ok, Enum.map(nodes, &pull_request(repo, &1)), next}
  end

  defp page(query, variables, [{first, comments, reviews} | smaller]) do
    sized = Map.merge(variables, %{first: first, comments: comments, reviews: reviews})

    with {:ok, nodes, info} <- items(query, sized),
         {:ok, nodes} <- complete(query, sized, nodes) do
      next = if info["hasNextPage"], do: info["endCursor"]

      # Following it would read this page for ever.
      if next && next == variables.after,
        do: {:error, :invalid_cursor},
        else: {:ok, nodes, next}
    else
      {:error, :too_costly} when smaller != [] -> page(query, variables, smaller)
      failure -> failure
    end
  end

  defp items(query, variables) do
    case Client.graphql(query, variables) do
      {:ok, %{"repository" => %{"items" => %{"nodes" => nodes, "pageInfo" => info}}}} ->
        {:ok, Enum.reject(nodes, &is_nil/1), info}

      {:ok, _no_repository} ->
        {:error,
         {:github_access, "GitHub returned nothing for #{variables.owner}/#{variables.name}"}}

      failure ->
        failure
    end
  end

  # Reads the rest of the discussion of a page that asked for only a part of it.
  defp complete(query, %{comments: size} = variables, [node]) when size < @comments do
    if more?(node, "comments", @comments) or more?(node, "reviews", @reviews) do
      rest =
        Map.merge(variables, %{
          commentsAfter: node["comments"]["pageInfo"]["endCursor"],
          reviewsAfter: node["reviews"]["pageInfo"]["endCursor"]
        })

      with {:ok, [more], _info} <- items(query, rest),
           joined = node |> join(more, "comments", @comments) |> join(more, "reviews", @reviews),
           true <- more["number"] == node["number"] and joined != node do
        complete(query, variables, [joined])
      else
        {:ok, _nodes, _info} -> {:error, :listing_changed}
        false -> {:error, :listing_changed}
        failure -> failure
      end
    else
      {:ok, [node]}
    end
  end

  defp complete(_query, _variables, nodes), do: {:ok, nodes}

  defp more?(node, key, max),
    do: node[key]["pageInfo"]["hasNextPage"] == true and length(node[key]["nodes"]) < max

  # Past the end there is nothing, and no cursor: the last one stays.
  defp join(node, more, key, max) do
    %{"nodes" => nodes, "pageInfo" => info} = more[key]
    cursor = info["endCursor"] || node[key]["pageInfo"]["endCursor"]

    Map.put(node, key, %{
      "nodes" => Enum.take(node[key]["nodes"] ++ nodes, max),
      "pageInfo" => %{info | "endCursor" => cursor}
    })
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
      "# #{text(node["title"])}\n\n" <>
        "Pull request ##{node["number"]} in #{owner}/#{name} by @#{login(node["author"])}, " <>
        "merged #{String.slice(node["mergedAt"] || "", 0, 10)}"

    intro = Enum.join([header | List.delete([text(node["body"])], "")], "\n\n")
    comments = entries(node, "comments", &"@#{login(&1["author"])}")
    reviews = entries(node, "reviews", &"@#{login(&1["author"])} (#{verdict(&1["state"])})")
    {reviews, left} = fit(reviews, @max_bytes - byte_size(intro <> @headings))
    {comments, _left} = fit(comments, left)

    Enum.join([intro | section("Comments", comments) ++ section("Reviews", reviews)], "\n\n") <>
      "\n"
  end

  defp entries(node, key, who) do
    for item <- discussion(node, key),
        body = text(item["body"]),
        body != "",
        do: "**#{who.(item)}:** #{body}"
  end

  # The entries in order, without those there is no room `left` for, each with the
  # blank line before it.
  defp fit(entries, left) do
    Enum.flat_map_reduce(entries, left, fn entry, left ->
      size = byte_size(entry) + 2
      if size <= left, do: {[entry], left - size}, else: {[], left}
    end)
  end

  defp section(_title, []), do: []
  defp section(title, entries), do: ["## #{title}" | entries]

  defp verdict(state), do: state |> String.downcase() |> String.replace("_", " ")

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

  # Text typed on github.com has Windows line endings. A NUL would make the document
  # count as binary.
  defp text(nil), do: ""
  defp text(body), do: body |> String.replace(["\r\n", "\0"], &newline/1) |> String.trim()

  defp newline("\r\n"), do: "\n"
  defp newline(_nul), do: ""
end
