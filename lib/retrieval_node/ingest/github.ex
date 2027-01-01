defmodule RetrievalNode.Ingest.GitHub do
  @moduledoc """
  The pull requests and the issues of a GitHub repository, rendered as markdown.

  They are read from the repository's `pullRequests` and `issues` connections rather
  than from GitHub's search, which returns at most 1,000 results, finds nothing
  (instead of failing) in a repository the token can't see, and doesn't follow a rename.

  A document is the title, who wrote it, when it was opened, merged or closed, an
  issue's labels and assignees, the description, then the comments and the reviews that
  have a text, as long as the whole stays within 256 KB: anyone can comment on a public
  repository, and an oversized document would not be indexed at all. The description is
  never cut. The comments on lines of the diff are not read. What people wrote is not
  escaped, so a text can imitate a review; `reviewers` is what GitHub says.

  Left out of the discussion and of `reviewers`: bots, AI reviewers, comments hidden
  on GitHub, and the token owner's own reviews not submitted yet, which only they can
  see.

  Only `text` is scrubbed for secrets before it is indexed, so the `metadata` holds
  no free text: the title and the labels are only in `text`.
  """

  alias RetrievalNode.GitHub.Client

  # What is read of each.
  @comments 100
  @reviews 50
  # Items per page. The position is saved after each page, so one must be read
  # well within a job's 18 minutes, even if GitHub takes its 10 seconds for each
  # request: 8 at once, then each alone, then each in 10 parts make 89 requests.
  @listed 8
  # {items, comments, reviews} per request. When GitHub gives up on a query,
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

  @list_pulls """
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

  @list_issues """
  query($owner: String!, $name: String!, $states: [IssueState!], $order: IssueOrder!,
        $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      items: issues(states: $states, first: $first, after: $after, orderBy: $order) {
        pageInfo { hasNextPage endCursor }
        nodes { id number state updatedAt closedAt author { login __typename } }
      }
    }
  }
  """

  @lists %{
    merged_pulls: {@list_pulls, ~w(MERGED)},
    all_pulls: {@list_pulls, ~w(OPEN CLOSED MERGED)},
    issues: {@list_issues, ~w(OPEN CLOSED)}
  }

  @read_pulls """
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

  # Not the same query, so that a token that may only read issues is not asked about
  # pull requests.
  @read_issues """
  query($ids: [ID!]!, $comments: Int!, $commentsAfter: String,
        $moreComments: Boolean! = true) {
    nodes(ids: $ids) {
      ... on Issue {
        __typename id number title body url state stateReason createdAt updatedAt closedAt
        author { login __typename }
        labels(first: 20) { nodes { name } }
        assignees(first: 10) { nodes { login } }
        comments(first: $comments, after: $commentsAfter) @include(if: $moreComments) {
          pageInfo { hasNextPage endCursor }
          nodes { body isMinimized author { login __typename } }
        }
      }
    }
  }
  """

  # With the variables each has.
  @comment_variables ~w(ids comments commentsAfter moreComments)a
  @reads %{
    pulls: {@read_pulls, @comment_variables ++ ~w(reviews reviewsAfter moreReviews)a},
    issues: {@read_issues, @comment_variables}
  }

  # AI reviewers that may come as an ordinary account, not as a "Bot". Lowercase.
  @ai_logins ~w(copilot copilot-pull-request-reviewer copilot-swe-agent coderabbitai
                gemini-code-assist sourcery-ai greptile-apps ellipsis-dev
                qodo-merge-pro devin-ai-integration cursor claude)

  @typedoc """
  `state` is open, merged or closed; `ended_at` is when a pull request was merged or an
  issue closed, nil if it wasn't.
  """
  @type listed :: %{
          id: String.t(),
          number: pos_integer(),
          state: String.t(),
          updated_at: String.t(),
          ended_at: String.t() | nil,
          bot?: boolean()
        }
  @type document :: %{number: pos_integer(), text: String.t(), metadata: map()}

  @doc """
  Lists one page of the pull requests or the issues of `{owner, name}`, after the cursor
  `after_cursor` (nil for the first page): latest update first, or in the order they
  were `:created`. Returns them with the next page's cursor, nil on the last one.
  """
  @spec list({String.t(), String.t()}, which, :updated | :created, String.t() | nil) ::
          {:ok, [listed()], String.t() | nil} | Client.failure()
        when which: :merged_pulls | :all_pulls | :issues
  def list({owner, name}, which, order, after_cursor) do
    {query, states} = @lists[which]
    page = %{states: states, order: @orders[order], first: @listed, after: after_cursor}

    case Client.graphql(query, Map.merge(page, %{owner: owner, name: name})) do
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
      ended_at: node["mergedAt"] || node["closedAt"],
      bot?: bot?(node["author"])
    }
  end

  @doc """
  Reads listed items of `repo`, all of a kind, all or none. One that GitHub can't return even in parts
  fails them all: skipping it would, when GitHub is down, skip every one.
  """
  @spec read({String.t(), String.t()}, :pulls | :issues, [listed()]) ::
          {:ok, [document()]} | Client.failure()
  def read(repo, kind, listed) do
    listed |> Enum.map(& &1.id) |> read_sized(repo, kind, @sizes)
  end

  # Renders each answer before the next one is asked for: it is much smaller.
  defp read_sized(ids, repo, kind, [{size, comments, reviews} | smaller]) do
    ids
    |> Enum.chunk_every(size)
    |> Enum.reduce_while({:ok, []}, fn ids, {:ok, done} ->
      result =
        case nodes(%{kind: kind, ids: ids, comments: comments, reviews: reviews}) do
          {:ok, nodes} -> {:ok, Enum.map(nodes, &document(repo, &1))}
          {:error, :too_costly} when smaller != [] -> read_sized(ids, repo, kind, smaller)
          failure -> failure
        end

      case result do
        {:ok, documents} -> {:cont, {:ok, done ++ documents}}
        failure -> {:halt, failure}
      end
    end)
  end

  defp ask(%{kind: kind} = variables) do
    {query, names} = @reads[kind]
    Client.graphql(query, Map.take(variables, names))
  end

  # One that is missing was listed a moment ago: list the page again.
  defp nodes(%{ids: ids} = variables) do
    with {:ok, %{"nodes" => nodes}} <- ask(variables) do
      if Enum.map(nodes, & &1["id"]) == ids,
        do: complete(nodes, variables),
        else: {:error, :item_missing}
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
    case variables |> Map.merge(rest) |> ask() do
      {:ok, %{"nodes" => [%{} = more]}} ->
        joined = node |> join(more, "comments", @comments) |> join(more, "reviews", @reviews)

        if joined == node,
          do: {:error, :discussion_incomplete},
          else: complete([joined], variables)

      {:ok, _missing} ->
        {:error, :item_missing}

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

  defp document(repo, %{"__typename" => "Issue", "number" => number} = node) do
    state = String.downcase(node["state"])

    metadata =
      Map.merge(issue_metadata(state, node), %{
        "name" => "Issue ##{number} [#{state}]",
        "issue" => number,
        "url" => node["url"],
        "state" => state,
        "author" => login(node["author"]),
        "assignees" => node |> nodes("assignees") |> Enum.map(&login/1)
      })

    %{number: number, text: render(repo, node), metadata: metadata}
  end

  defp document(repo, %{"number" => number} = node) do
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

  # `GitHubDocs` removes by the date what is older than the source's `max_age`.
  defp issue_metadata("open", node), do: %{"updated_at" => node["updatedAt"]}

  defp issue_metadata("closed", node) do
    reason = node["stateReason"]
    metadata = %{"closed_at" => node["closedAt"]}
    if reason, do: Map.put(metadata, "state_reason", String.downcase(reason)), else: metadata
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
        "#{if node["__typename"] == "Issue", do: "Issue", else: "Pull request"} ##{node["number"]} " <>
        "in #{owner}/#{name} by @#{login(node["author"])}, " <>
        status(node) <>
        named("Labels", for(label <- nodes(node, "labels"), do: text(label["name"]))) <>
        named("Assignees", for(user <- nodes(node, "assignees"), do: "@#{login(user)}"))

    intro = Enum.join([header | List.delete([text(node["body"])], "")], "\n\n")
    comments = entries(node, "comments", &"@#{login(&1["author"])}")
    reviews = entries(node, "reviews", &"@#{login(&1["author"])} (#{words(&1["state"])})")
    {reviews, left} = fit(reviews, @max_bytes - byte_size(intro <> @headings))
    {comments, _left} = fit(comments, left)

    Enum.join([intro | section("Comments", comments) ++ section("Reviews", reviews)], "\n\n") <>
      "\n"
  end

  defp named(_title, []), do: ""
  defp named(title, names), do: "\n#{title}: #{Enum.join(names, ", ")}"

  defp status(%{"__typename" => "Issue", "state" => "OPEN"} = node),
    do: "opened #{date(node["createdAt"])}"

  defp status(%{"__typename" => "Issue"} = node) do
    reason = if node["stateReason"], do: " as #{words(node["stateReason"])}"
    "opened #{date(node["createdAt"])}, closed #{date(node["closedAt"])}#{reason}"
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

  @doc """
  The entries in order, without those there is no room `left` for, each with the blank
  line before it, and the room left then.
  """
  @spec fit([String.t()], integer()) :: {[String.t()], integer()}
  def fit(entries, left) do
    Enum.flat_map_reduce(entries, left, fn entry, left ->
      size = byte_size(entry) + 2
      if size <= left, do: {[entry], left - size}, else: {[], left}
    end)
  end

  defp section(_title, []), do: []
  defp section(title, entries), do: ["## #{title}" | entries]

  defp words(state), do: state |> String.downcase() |> String.replace("_", " ")

  defp discussion(node, key) do
    Enum.reject(nodes(node, key), fn item ->
      item["isMinimized"] == true or item["state"] == "PENDING" or
        bot?(item["author"])
    end)
  end

  defp nodes(node, key), do: for(%{} = item <- get_in(node, [key, "nodes"]) || [], do: item)

  defp bot?(%{"__typename" => "Bot"}), do: true

  defp bot?(%{"login" => login}),
    do: String.ends_with?(login, "[bot]") or String.downcase(login) in @ai_logins

  defp bot?(_deleted_account), do: false

  @doc "The login of an account. GitHub shows a deleted one as \"ghost\"."
  @spec login(map() | nil) :: String.t()
  def login(%{"login" => login}), do: login
  def login(_), do: "ghost"

  @doc """
  Text typed on github.com, which has Windows line endings, trimmed, "" for nil. A NUL
  would make the document count as binary.
  """
  @spec text(String.t() | nil) :: String.t()
  def text(nil), do: ""
  def text(body), do: body |> String.replace(["\r\n", "\0"], &newline/1) |> String.trim()

  defp newline("\r\n"), do: "\n"
  defp newline(_nul), do: ""
end
