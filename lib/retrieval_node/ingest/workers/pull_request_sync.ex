defmodule RetrievalNode.Ingest.Workers.PullRequestSync do
  @moduledoc """
  Indexes the merged pull requests of a git source on github.com that has
  `pull_requests = true` in sources.toml, each as one document (`Ingest.GitHub`
  renders it). A comment or a review after the merge counts as an update, so the next
  sync stages it again.

  More options of the source:

    * `open_pull_requests` adds the open ones, drafts included. One that is merged
      keeps its path, so its document is replaced; one closed without a merge is
      removed.
    * `bot_pull_requests` adds the open ones that bots opened. Merged ones are always
      indexed.
    * `max_age` (`MaxAge`) leaves out what was merged or, if open, last updated before.

  Each run removes what these no longer let in. `Ingest.GitHubSync` describes the rest
  of how a run goes.
  """
  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    # See RepoSync. The source's other syncs may run at the same time.
    unique: [
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  import Ecto.Query, only: [dynamic: 2]

  alias RetrievalNode.Ingest.{GitHub, GitHubDocs, GitHubSync, MaxAge}

  # The option in sources.toml, and this worker's key in the cursor.
  @key "pull_requests"
  @kind "pulls"
  @scope ~w(open_pull_requests bot_pull_requests max_age)

  @doc "See `GitHubSync.due/2`."
  @spec due(Ecto.Queryable.t()) :: Ecto.Query.t()
  def due(query), do: GitHubSync.due(query, @key)

  @doc "See `GitHubSync.now/2`."
  @spec now(Ecto.UUID.t()) :: Oban.Job.changeset()
  def now(source_id), do: GitHubSync.now(__MODULE__, source_id)

  @impl Oban.Worker
  def timeout(_job), do: GitHubSync.timeout()

  @impl Oban.Worker
  def backoff(job), do: GitHubSync.backoff(job)

  @impl Oban.Worker
  def perform(job), do: GitHubSync.perform(job, @key, @kind, &sync/2)

  defp sync(source, repo) do
    scope = Map.take(source.config, @scope)
    which = if scope["open_pull_requests"], do: :all_pulls, else: :merged_pulls

    GitHubDocs.pull(source, %{
      kind: @kind,
      key: @key,
      scope: scope,
      outside: outside(scope),
      page: &GitHub.list(repo, which, &1, &2),
      rows: &rows(source, repo, scope, &1)
    })
  end

  # One closed after it was listed is left to the next pass, which finds it updated.
  defp rows(source, repo, scope, listed) do
    {closed, others} = Enum.split_with(listed, &(&1.state == "closed"))

    with {:ok, prs} <- GitHub.read(repo, :pulls, Enum.filter(others, &inside?(&1, scope))) do
      rows =
        for pr <- prs,
            pr.metadata["state"] != "closed",
            do: GitHubDocs.row(source, @kind, pr.number, pr.text, pr.metadata)

      {:ok, GitHubDocs.deletions(source, @kind, Enum.map(closed, & &1.number)) ++ rows}
    end
  end

  # The same rule for what is listed and, in `outside/1`, for what is indexed.
  defp inside?(%{state: "open"} = pr, scope) do
    (scope["bot_pull_requests"] == true or not pr.bot?) and
      pr.updated_at >= MaxAge.cutoff(scope)
  end

  defp inside?(pr, scope), do: (pr.ended_at || "") >= MaxAge.cutoff(scope)

  defp outside(scope) do
    open? = scope["open_pull_requests"] == true
    bots? = scope["bot_pull_requests"] == true

    dynamic(
      [d],
      (d.state == "open" and (not (^open?) or (d.bot and not (^bots?)))) or
        d.dated < ^MaxAge.cutoff(scope)
    )
  end
end
