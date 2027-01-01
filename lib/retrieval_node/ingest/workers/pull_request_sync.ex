defmodule RetrievalNode.Ingest.Workers.PullRequestSync do
  @moduledoc """
  Indexes the merged pull requests of a git source on github.com that has
  `pull_requests = true` in sources.toml, each as one document (`Ingest.GitHub`
  renders it, `Ingest.GitHubDocs` stages it and keeps the position). A comment or a
  review after the merge counts as an update, so the next sync stages it again.

  With the option off, every indexed one is staged for deletion, without asking
  GitHub. `due/1` keeps selecting a source until none is left, so turning the
  option off while a sync is running is not lost.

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
  alias RetrievalNode.Ingest.{GitHubDocs, Rechunk}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  # The option in sources.toml, and this worker's key in the cursor.
  @key "pull_requests"
  @kind "pulls"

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
    listing = %{
      key: @key,
      page: &Ingest.GitHub.list_merged(repo, &1, &2),
      rows: fn listed ->
        with {:ok, prs} <- Ingest.GitHub.read(repo, listed),
             do: {:ok, Enum.map(prs, &row(source, &1))}
      end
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

  defp row(source, pr),
    do: GitHubDocs.row(source, GitHubDocs.path(@kind, pr.number), pr.text, pr.metadata)
end
