defmodule RetrievalNode.Ingest.Workers.PullRequestSync do
  @moduledoc """
  Indexes the merged pull requests of a git source on github.com that has
  `pull_requests = true` in sources.toml, each as one document (`Ingest.GitHub`
  renders it, `Ingest.GitHubDocs` stages it and keeps the position). A comment or a
  review after the merge counts as an update, so the next sync stages it again.

  More options of the source:

    * `open_pull_requests` adds the open ones, drafts included. One that is merged
      keeps its path, so its document is replaced; one closed without a merge is
      removed.
    * `bot_pull_requests` adds the open ones that bots opened. Merged ones are always
      indexed.
    * `max_age` (`MaxAge`) leaves out what was merged or, if open, last updated before.

  Each run removes what these no longer let in. With `pull_requests` off, every
  indexed one is staged for deletion, without asking GitHub. `due/1` keeps selecting
  a source until none is left, so turning it off while a sync is running is not lost.

  `args["rechunk"]` (`Ingest.Rechunk`) fetches everything again and stages it with
  `force: true`. It is moved into the cursor first, so a retry doesn't start over.

  A run is bounded by pages, then snoozes, and is killed after 18 minutes, before
  Lifeline (20) would start a second one beside it. Every page is saved.
  """
  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    # See RepoSync. `RepoSync` of the same source may run at the same time.
    unique: [
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  import Ecto.Query

  require Logger

  alias RetrievalNode.GitHub
  alias RetrievalNode.Ingest
  alias RetrievalNode.Ingest.{GitHubDocs, MaxAge, Rechunk}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # The option in sources.toml, and this worker's key in the cursor.
  @key "pull_requests"
  @kind "pulls"
  @scope ~w(open_pull_requests bot_pull_requests max_age)

  @doc "Of the git sources in `query`, those with pull requests to sync or to remove."
  @spec due(Ecto.Queryable.t()) :: Ecto.Query.t()
  def due(query) do
    from s in query,
      left_join: st in SyncState,
      on: st.source_id == s.id,
      where: s.source_type == :git_repo,
      where:
        fragment("? @> ?", s.config, ^%{@key => true}) or
          fragment("jsonb_exists(?, ?)", st.cursor, ^@key)
  end

  @doc """
  The job that syncs a source now. One that waits, perhaps hours for a rate limit, is
  brought forward: the option may be off since, and removing needs no request.
  """
  @spec now(Ecto.UUID.t()) :: Oban.Job.changeset()
  def now(source_id) do
    replace = [scheduled: [:scheduled_at], retryable: [:scheduled_at]]
    new(%{"source_id" => source_id}, scheduled_at: DateTime.utc_now(), replace: replace)
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(18)

  # A minute is the least GitHub asks for after a rate limit that names no time.
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: 60 * 2 ** (attempt - 1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id}} = job) do
    source = Repo.get!(Source, source_id)
    repo = GitHub.repo(source.identifier)

    cond do
      not Source.syncable?(source) ->
        Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
        {:cancel, :ineligible}

      (source.config || %{})[@key] != true ->
        GitHubDocs.purge!(source, @kind, @key)

      is_nil(repo) ->
        {:cancel, :not_on_github}

      true ->
        if job.args["rechunk"] do
          GitHubDocs.rechunk!(source, @key)
          Rechunk.checkpoint(job, nil)
        end

        sync(source, repo)
    end
  end

  defp sync(source, repo) do
    scope = Map.take(source.config, @scope)
    which = if scope["open_pull_requests"], do: :all, else: :merged

    listing = %{
      kind: @kind,
      key: @key,
      scope: scope,
      outside: outside(scope),
      page: &Ingest.GitHub.list(repo, which, &1, &2),
      rows: &rows(source, repo, scope, &1)
    }

    case GitHubDocs.pull(source, listing) do
      # Retrying can't help until the server restarts with a token.
      {:error, {:not_configured, vars} = reason} ->
        warn(source, "credentials missing, set #{Enum.join(vars, ", ")}")
        {:cancel, reason}

      {:error, {:github_access, message}} = error ->
        warn(source, message)
        error

      result ->
        result
    end
  end

  defp warn(source, message),
    do: Logger.warning("source=#{source.name} pull requests not synced: #{message}")

  # One closed after it was listed is left to the next pass, which finds it updated.
  defp rows(source, repo, scope, listed) do
    {closed, others} = Enum.split_with(listed, &(&1.state == "closed"))

    with {:ok, prs} <- Ingest.GitHub.read(repo, Enum.filter(others, &inside?(&1, scope))) do
      rows = for pr <- prs, pr.metadata["state"] != "closed", do: row(source, pr)
      {:ok, GitHubDocs.deletions(source, @kind, Enum.map(closed, & &1.number)) ++ rows}
    end
  end

  # The same rule for what is listed and, in `outside/1`, for what is indexed.
  defp inside?(%{state: "open"} = pr, scope) do
    (scope["bot_pull_requests"] == true or not pr.bot?) and
      pr.updated_at >= MaxAge.cutoff(scope)
  end

  defp inside?(pr, scope), do: (pr.merged_at || "") >= MaxAge.cutoff(scope)

  defp outside(scope) do
    open? = scope["open_pull_requests"] == true
    bots? = scope["bot_pull_requests"] == true

    dynamic(
      [d],
      (d.state == "open" and (not (^open?) or (d.bot and not (^bots?)))) or
        d.dated < ^MaxAge.cutoff(scope)
    )
  end

  defp row(source, pr),
    do: GitHubDocs.row(source, GitHubDocs.path(@kind, pr.number), pr.text, pr.metadata)
end
