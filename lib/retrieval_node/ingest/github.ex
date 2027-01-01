defmodule RetrievalNode.Ingest.GitHub do
  @moduledoc """
  The pull requests of a GitHub repository, rendered as markdown.

  They are read from the repository's `pullRequests` connection rather than from
  GitHub's search, which returns at most 1,000 results, finds nothing (instead of
  failing) in a repository the token can't see, and doesn't follow a rename.

  A document is the title, who wrote it, when it was merged or opened, the description,
  then the comments and the reviews that have a text, as long as the whole stays
  within 256 KB: anyone can comment on a public repository, and an oversized document
  would not be indexed at all. The description is never cut. The comments on lines of
  the diff are not read. What people wrote is not escaped, so a text can imitate a
  review; `reviewers` is what GitHub says.

  Left out of the discussion and of `reviewers`: bots, AI reviewers, comments hidden
  on GitHub, and the token owner's own reviews not submitted yet, which only they can
  see.

  Only `text` is scrubbed for secrets before it is indexed, so the `metadata` holds
  no free text: the title is only in `text`.
  """

  alias RetrievalNode.GitHub.Client

  # What is read of each pull request.
  @comments 100
  @reviews 50
  # Pull requests per page. The position is saved after each page, so one must be
  # read well within a job's 18 minutes, even if GitHub takes its 10 seconds for each
  # request: 8 at once, then each alone, then each in 10 parts make 89 requests.
  @listed 8
  # {pull requests, comments, reviews} per request. When GitHub gives up on a query,
  # the next, smaller, size is tried. With the last one, the rest of the discussion
  # takes more requests (`complete/2`).
  @sizes [{@listed, @comments, @reviews}, {1, @comments, @reviews}, {1, 10, 10}]
  @orders %{
    updated: %{field: "UPDATED_AT", direction: "DESC"},
    created: %{field: "CREATED_AT", direction: "ASC"}
  }
  # As much as `RepoSync` indexes of a file.
  @max_bytes 256 * 1024
  # What a document has besides its introduction and its entries.
  @headings "\n\n## Comments\n\n## Reviews\n"

  @list """
  query($owner: String!, $name: String!, $states: [PullRequestState!], $order: IssueOrder!,
        $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      items: pullRequests(states: $states, first: $first, after: $after, orderBy: $order) {
        pageInfo { hasNextPage endCursor }
        nodes { id number state updatedAt mergedAt author { login __typename } }
      }
    }
  }
  """

  @read """
  query($ids: [ID!]!, $comments: Int!, $reviews: Int!,
        $commentsAfter: String, $reviewsAfter: String,
        $moreComments: Boolean! = true, $moreReviews: Boolean! = true) {
    nodes(ids: $ids) {
      ... on PullRequest {
        id number title body url state isDraft createdAt updatedAt mergedAt
        author { login __typename }
        comments(first: $comments, after: $commentsAfter) @include(if: $moreComments) {
          pageInfo { hasNextPage endCursor }
          nodes { body isMinimized author { login __typename } }
        }
        reviews(first: $reviews, after: $reviewsAfter) @include(if: $moreReviews) {
          pageInfo { hasNextPage endCursor }
          nodes { body state isMinimized author { login __typename } }
        }
      }
    }
  }
  """

  # AI reviewers that may come as an ordinary account, not as a "Bot". Lowercase.
  @ai_logins ~w(copilot copilot-pull-request-reviewer copilot-swe-agent coderabbitai
                gemini-code-assist sourcery-ai greptile-apps ellipsis-dev
                qodo-merge-pro devin-ai-integration cursor claude)

  @typedoc "`state` is open, merged or closed; `merged_at` is nil unless merged."
  @type listed :: %{
          id: String.t(),
          number: pos_integer(),
          state: String.t(),
          updated_at: String.t(),
          merged_at: String.t() | nil,
          bot?: boolean()
        }
  @type pull_request :: %{number: pos_integer(), text: String.t(), metadata: map()}

  @doc """
  Lists one page of the pull requests of `{owner, name}`, `:merged` ones or `:all`,
  after the cursor `after_cursor` (nil for the first page): latest update first, or in
  the order they were `:created`. Returns them with the next page's cursor, nil on the
  last one.
  """
  @spec list({String.t(), String.t()}, :merged | :all, :updated | :created, String.t() | nil) ::
          {:ok, [listed()], String.t() | nil} | Client.failure()
  def list({owner, name}, which, order, after_cursor) do
    states = if which == :all, do: ~w(OPEN CLOSED MERGED), else: ~w(MERGED)
    page = %{states: states, order: @orders[order], first: @listed, after: after_cursor}

    case Client.graphql(@list, Map.merge(page, %{owner: owner, name: name})) do
      {:ok, %{"repository" => %{"items" => %{"nodes" => nodes, "pageInfo" => info}}}} ->
        listed = for %{} = node <- nodes, do: listed(node)
        next = if info["hasNextPage"], do: info["endCursor"]
        # Following the same cursor would read this page for ever.
        if next && next == after_cursor, do: {:error, :invalid_cursor}, else: {:ok, listed, next}

      {:ok, _no_repository} ->
        {:error, {:github_access, "GitHub returned nothing for #{owner}/#{name}"}}

      failure ->
        failure
    end
  end

  defp listed(node) do
    %{
      id: node["id"],
      number: node["number"],
      state: String.downcase(node["state"]),
      updated_at: node["updatedAt"],
      merged_at: node["mergedAt"],
      bot?: bot?(node["author"])
    }
  end

  @doc """
  Reads listed pull requests of `repo`, all or none. One that GitHub can't return even
  in parts fails them all: skipping it would, when GitHub is down, skip every one.
  """
  @spec read({String.t(), String.t()}, [listed()]) ::
          {:ok, [pull_request()]} | Client.failure()
  def read(repo, listed) do
    listed |> Enum.map(& &1.id) |> read_sized(repo, @sizes)
  end

  # Renders each answer before the next one is asked for: it is much smaller.
  defp read_sized(ids, repo, [{size, comments, reviews} | smaller]) do
    ids
    |> Enum.chunk_every(size)
    |> Enum.reduce_while({:ok, []}, fn ids, {:ok, done} ->
      result =
        case nodes(%{ids: ids, comments: comments, reviews: reviews}) do
          {:ok, nodes} -> {:ok, Enum.map(nodes, &pull_request(repo, &1))}
          {:error, :too_costly} when smaller != [] -> read_sized(ids, repo, smaller)
          failure -> failure
        end

      case result do
        {:ok, prs} -> {:cont, {:ok, done ++ prs}}
        failure -> {:halt, failure}
      end
    end)
  end

  # One that is missing was listed a moment ago: list the page again.
  defp nodes(%{ids: ids} = variables) do
    with {:ok, %{"nodes" => nodes}} <- Client.graphql(@read, variables) do
      if Enum.map(nodes, & &1["id"]) == ids,
        do: complete(nodes, variables),
        else: {:error, :pull_request_missing}
    end
  end

  # Reads the rest of the discussion when only a part of it was asked for. Asks only
  # for what is missing: more could make GitHub give up again.
  defp complete([node], %{comments: size} = variables) when size < @comments do
    rest = %{
      moreComments: more?(node, "comments", @comments),
      commentsAfter: node["comments"]["pageInfo"]["endCursor"],
      moreReviews: more?(node, "reviews", @reviews),
      reviewsAfter: node["reviews"]["pageInfo"]["endCursor"]
    }

    if rest.moreComments or rest.moreReviews,
      do: read_on(node, variables, rest),
      else: {:ok, [node]}
  end

  defp complete(nodes, _variables), do: {:ok, nodes}

  defp read_on(node, variables, rest) do
    case Client.graphql(@read, Map.merge(variables, rest)) do
      {:ok, %{"nodes" => [%{} = more]}} ->
        joined = node |> join(more, "comments", @comments) |> join(more, "reviews", @reviews)

        if joined == node,
          do: {:error, :discussion_incomplete},
          else: complete([joined], variables)

      {:ok, _missing} ->
        {:error, :pull_request_missing}

      # Not the listing's cursor, for which the whole pass would start over.
      {:error, :invalid_cursor} ->
        {:error, :discussion_incomplete}

      failure ->
        failure
    end
  end

  defp more?(node, key, max),
    do: node[key]["pageInfo"]["hasNextPage"] == true and length(node[key]["nodes"]) < max

  defp join(node, more, key, _max) when not is_map_key(more, key), do: node

  # An empty page has no cursor: the last one stays.
  defp join(node, more, key, max) do
    %{"nodes" => nodes, "pageInfo" => info} = more[key]
    cursor = info["endCursor"] || node[key]["pageInfo"]["endCursor"]

    Map.put(node, key, %{
      "nodes" => Enum.take(node[key]["nodes"] ++ nodes, max),
      "pageInfo" => %{info | "endCursor" => cursor}
    })
  end

  defp pull_request(repo, %{"number" => number} = node) do
    state = String.downcase(node["state"])

    metadata =
      Map.merge(state_metadata(state, node), %{
        "pr" => number,
        "url" => node["url"],
        "state" => state,
        "author" => login(node["author"]),
        "reviewers" => reviewers(node)
      })

    %{number: number, text: render(repo, node), metadata: metadata}
  end

  defp state_metadata("merged", node),
    do: %{"name" => "PR ##{node["number"]}", "merged_at" => node["mergedAt"]}

  # `GitHubDocs` removes by these what the source's options leave out.
  defp state_metadata(state, node) do
    flags = [{"draft", node["isDraft"]}, {"bot", bot?(node["author"])}]

    for({flag, true} <- flags, into: %{}, do: {flag, true})
    |> Map.put("name", "PR ##{node["number"]} [#{state}]")
    |> Map.put("updated_at", node["updatedAt"])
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
        status(node)

    intro = Enum.join([header | List.delete([text(node["body"])], "")], "\n\n")
    comments = entries(node, "comments", &"@#{login(&1["author"])}")
    reviews = entries(node, "reviews", &"@#{login(&1["author"])} (#{verdict(&1["state"])})")
    {reviews, left} = fit(reviews, @max_bytes - byte_size(intro <> @headings))
    {comments, _left} = fit(comments, left)

    Enum.join([intro | section("Comments", comments) ++ section("Reviews", reviews)], "\n\n") <>
      "\n"
  end

  defp status(%{"state" => "MERGED"} = node), do: "merged #{date(node["mergedAt"])}"
  defp status(%{"isDraft" => true} = node), do: "draft, opened #{date(node["createdAt"])}"
  defp status(node), do: "opened #{date(node["createdAt"])}, not merged"

  defp date(time), do: String.slice(time || "", 0, 10)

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
