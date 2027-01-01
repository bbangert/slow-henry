defmodule RetrievalNode.Ingest.Releases do
  @moduledoc """
  The published releases of a GitHub repository, rendered as markdown, for
  `Workers.ReleaseSync`.

  A document is the release's name and tag, who published it and when, its notes, then
  the pull requests and the other commits it has that the release before it hasn't.

  Those come from the mirror that `RepoSync` keeps, not from GitHub: they are the
  first-parent history that no release before it has. A merge commit (`Merge pull request #12
  from …`, whose body starts with the title) and a squash merge (`Fix login (#12)`) are
  a pull request. Before it are the releases whose commit it contains, so that a fix on a
  maintenance branch is compared with its own branch; the one named is the latest
  published of them. For a stable release, pre-releases don't count.

  As in `Ingest.GitHub`, only `text` is scrubbed for secrets before it is indexed, so
  the metadata holds no free text.
  """

  alias RetrievalNode.GitHub.Client
  alias RetrievalNode.Ingest.{GitHub, GitMirror, Scrubber}

  # Releases listed per request, and requests: a run lists them all.
  @listed 50
  @max_pages 60
  # Commits looked at, and lines listed, pull requests first.
  @max_commits 1000
  @max_lines 300
  @max_bytes 256 * 1024

  @list """
  query($owner: String!, $name: String!, $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      releases(first: $first, after: $after, orderBy: {field: CREATED_AT, direction: DESC}) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id databaseId tagName url isDraft isPrerelease publishedAt updatedAt
          tagCommit { oid }
        }
      }
    }
  }
  """

  @read """
  query($ids: [ID!]!) {
    nodes(ids: $ids) {
      ... on Release { id name description author { login __typename } }
    }
  }
  """

  @merge ~r/\AMerge pull request #(\d+) from /
  @squash ~r/\A(.+?)\s*\(#(\d+)\)\z/

  @typedoc "`commit` is nil if the tag is gone. `id` is a number, `node_id` what GitHub reads by."
  @type listed :: %{
          id: pos_integer(),
          node_id: String.t(),
          tag: String.t(),
          url: String.t(),
          prerelease?: boolean(),
          published_at: String.t(),
          updated_at: String.t(),
          commit: String.t() | nil
        }
  @typedoc "`lines` are markdown, `more` how many were left out, `previous` is a tag."
  @type changes :: %{
          previous: String.t() | nil,
          pull_requests: [String.t()],
          commits: [String.t()],
          more: non_neg_integer()
        }
  @type document :: %{id: pos_integer(), text: String.t(), metadata: map()}

  @doc """
  The published releases of `{owner, name}`, latest first. Of more than
  #{@listed * @max_pages}, those created last.
  """
  @spec list({String.t(), String.t()}) :: {:ok, [listed()]} | Client.failure()
  def list(repo), do: list(repo, nil, [], @max_pages)

  defp list(_repo, _after, pages, 0), do: {:ok, latest_first(pages)}

  defp list({owner, name} = repo, after_cursor, pages, left) do
    variables = %{owner: owner, name: name, first: @listed, after: after_cursor}

    case Client.graphql(@list, variables) do
      {:ok, %{"repository" => %{"releases" => %{"nodes" => nodes, "pageInfo" => info}}}} ->
        pages = [
          for(%{"isDraft" => false, "databaseId" => id} = node <- nodes, id, do: listed(node))
          | pages
        ]

        if info["hasNextPage"],
          do: list(repo, info["endCursor"], pages, left - 1),
          else: {:ok, latest_first(pages)}

      {:ok, _no_repository} ->
        {:error, {:github_access, "GitHub returned nothing for #{owner}/#{name}"}}

      failure ->
        failure
    end
  end

  defp latest_first(pages),
    do: pages |> Enum.concat() |> Enum.sort_by(&{&1.published_at, &1.id}, :desc)

  defp listed(node) do
    %{
      id: node["databaseId"],
      node_id: node["id"],
      tag: node["tagName"],
      url: node["url"],
      prerelease?: node["isPrerelease"],
      published_at: node["publishedAt"] || "",
      updated_at: node["updatedAt"],
      commit: node["tagCommit"]["oid"]
    }
  end

  @doc """
  What `release` has that none of the `releases` before it has, those whose commit it
  contains. `:unknown` if the mirror `slug` doesn't have its commit, yet or any more, or
  if the messages of the commits are too large to read.
  """
  @spec changes(String.t(), listed(), [listed()]) ::
          {:ok, changes() | :unknown} | {:error, term()}
  def changes(_slug, %{commit: nil}, _releases), do: {:ok, :unknown}

  def changes(slug, release, releases) do
    with {:ok, true} <- GitMirror.has_object?(slug, release.commit),
         others = for(%{commit: commit} when commit != nil <- releases, do: commit),
         {:ok, contained} <- GitMirror.contained(slug, release.commit, others),
         before = Enum.filter(releases, &before?(&1, release, contained)),
         commits = before |> Enum.map(& &1.commit) |> Enum.uniq(),
         {:ok, log} <- GitMirror.log(slug, release.commit, commits, @max_commits) do
      {:ok, log |> Enum.map(&change/1) |> changes(List.first(before))}
    else
      {:ok, false} -> {:ok, :unknown}
      # It would be again. Without this, one release would keep out all others.
      {:error, :output_too_large} -> {:ok, :unknown}
      error -> error
    end
  end

  # Another release of the same commit, as of each package of a monorepo, is not before.
  defp before?(other, release, contained) do
    other.commit != release.commit and MapSet.member?(contained, other.commit) and
      (release.prerelease? or not other.prerelease?)
  end

  defp changes(all, previous) do
    pulls = for({:pull, line} <- all, do: line) |> Enum.uniq()
    others = for {:commit, line} <- all, do: line
    shown = Enum.take(pulls, @max_lines)

    %{
      previous: previous && previous.tag,
      pull_requests: shown,
      commits: Enum.take(others, @max_lines - length(shown)),
      more: max(length(pulls) + length(others) - @max_lines, 0)
    }
  end

  defp change(%{subject: subject, body: body}) do
    merge = Regex.run(@merge, subject)
    squash = Regex.run(@squash, subject)

    cond do
      merge -> {:pull, String.trim("- ##{Enum.at(merge, 1)} #{first_line(body)}")}
      squash -> {:pull, "- ##{Enum.at(squash, 2)} #{Enum.at(squash, 1)}"}
      true -> {:commit, "- #{subject}"}
    end
  end

  defp first_line(body), do: body |> String.split("\n", parts: 2) |> hd() |> String.trim()

  @doc """
  A value that changes when `release` does, or when its changes become known. It doesn't
  follow the releases before it: one removed later still counts as such.
  """
  @spec revision(listed(), changes() | :known | :unknown) :: String.t()
  def revision(release, changes) do
    known? = release.commit != nil and changes != :unknown
    fields = [release.tag, release.prerelease?, release.published_at, release.updated_at]
    data = Jason.encode!([release.commit, known? | fields])
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  @doc """
  Reads the notes of `releases`, each with its changes, and renders them, without those
  GitHub doesn't find: one may have been deleted since it was listed.
  """
  @spec read({String.t(), String.t()}, [{listed(), changes() | :unknown}]) ::
          {:ok, [document()]} | Client.failure()
  def read(repo, releases) do
    ids = for {release, _changes} <- releases, do: release.node_id

    with {:ok, %{"nodes" => nodes}} <- Client.graphql(@read, %{ids: ids}) do
      safe = releases |> Enum.map(fn {release, _} -> release.tag end) |> without_secrets()

      found = for %{"id" => id} = node <- nodes, into: %{}, do: {id, node}

      {:ok,
       for(
         {release, _} = item <- releases,
         node = found[release.node_id],
         do: document(repo, item, node, safe)
       )}
    end
  end

  defp document(repo, {release, changes}, node, safe) do
    metadata =
      Map.merge(named(release, release.tag in safe), %{
        "published_at" => release.published_at,
        "author" => GitHub.login(node["author"]),
        "revision" => revision(release, changes)
      })

    metadata = if release.prerelease?, do: Map.put(metadata, "prerelease", true), else: metadata
    %{id: release.id, text: render(repo, release, changes, node), metadata: metadata}
  end

  # Anything can be in a tag, and the url has it too. Both are from the same answer, or a
  # release that got another tag since would have a url that wasn't scanned.
  defp named(%{tag: tag, url: url}, true),
    do: %{"name" => "Release #{tag}", "release" => tag, "url" => url}

  defp named(_release, false), do: %{"name" => "Release", "release" => "[REDACTED]"}

  # A scan takes a tenth of a second, whether of one tag or of all.
  defp without_secrets(tags) do
    if tags |> Enum.join("\n") |> no_secret?(), do: tags, else: Enum.filter(tags, &no_secret?/1)
  end

  defp no_secret?(text), do: match?({:ok, %{findings: []}}, Scrubber.scrub(text, :github_doc))

  defp render({owner, name}, release, changes, node) do
    title = GitHub.text(node["name"])
    previous = changes != :unknown && changes.previous

    header =
      "# #{if title == "", do: release.tag, else: title}\n\n" <>
        "#{if release.prerelease?, do: "Pre-release", else: "Release"} #{release.tag} of " <>
        "#{owner}/#{name} by @#{GitHub.login(node["author"])}, " <>
        "published #{String.slice(release.published_at, 0, 10)}" <>
        if(previous, do: "\nThe release before it: #{previous}", else: "")

    intro = Enum.join([header | List.delete([GitHub.text(node["description"])], "")], "\n\n")
    Enum.join([intro | sections(changes, @max_bytes - byte_size(intro) - 200)], "\n\n") <> "\n"
  end

  defp sections(:unknown, _left), do: []

  defp sections(changes, left) do
    {pulls, left} = GitHub.fit(changes.pull_requests, left)
    {commits, _left} = GitHub.fit(changes.commits, left)

    lists =
      for {title, [_ | _] = lines} <- [{"Pull requests", pulls}, {"Other commits", commits}],
          do: "## #{title}\n\n" <> Enum.join(lines, "\n")

    listed = length(changes.pull_requests) + length(changes.commits)
    more = changes.more + listed - length(pulls) - length(commits)
    if more > 0, do: lists ++ ["There are at least #{more} more."], else: lists
  end
end
