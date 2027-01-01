defmodule RetrievalNode.Ingest.Workers.IssueSync do
  @moduledoc """
  Indexes the issues of a git source on github.com that has `issues = true` in
  sources.toml, open and closed, each as one document (`Ingest.GitHub` renders it).
  `Ingest.GitHubSync` describes how a run goes.

  Issues that bots opened count like any other. The source's `max_age` (`MaxAge`)
  leaves out what was closed or, if open, last updated before.

  An issue that is deleted on GitHub, moved to another repository or made a discussion
  is just no longer listed, so it stays indexed until the option is turned off or it is
  too old for `max_age`.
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

  @key "issues"
  @kind "issues"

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
    scope = Map.take(source.config, ["max_age"])
    cutoff = MaxAge.cutoff(scope)

    GitHubDocs.pull(source, %{
      kind: @kind,
      key: @key,
      scope: scope,
      outside: dynamic([d], d.dated < ^cutoff),
      page: &GitHub.list(repo, :issues, &1, &2),
      rows: &rows(source, repo, cutoff, &1)
    })
  end

  defp rows(source, repo, cutoff, listed) do
    with {:ok, issues} <- GitHub.read(repo, :issues, Enum.filter(listed, &(dated(&1) >= cutoff))) do
      {:ok, for(i <- issues, do: GitHubDocs.row(source, @kind, i.number, i.text, i.metadata))}
    end
  end

  defp dated(%{state: "open"} = issue), do: issue.updated_at
  defp dated(issue), do: issue.ended_at || ""
end
