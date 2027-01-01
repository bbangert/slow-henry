defmodule RetrievalNode.Ingest.Rechunk do
  @moduledoc """
  Re-chunks what is already indexed, after a chunker change.

  A sync only stages what changed at the origin, and `FileIngest` skips a file
  whose content hash hasn't, so an unchanged file keeps its old chunks for
  good. `run/0` enqueues one sync per syncable source that stages everything
  again with `force: true`:

    * git: a full `RepoSync` (`"full" => true`), every file at `HEAD`, each
      with the language the current mapping gives it;
    * the pull requests, issues and releases of a git source (`GitHubSync.due/2`): all
      fetched again, with `"rechunk" => true`;
    * Drive and Jira: `DriveSync`/`JiraSync` with `"rechunk" => true`, every
      document or issue the source holds, fetched again from the origin.

  Nothing here writes chunks: the rows go through `pending_chunks` and each
  source's `SourceOwner` applies them like any sync's, so it is safe while the
  server is ingesting and search keeps answering from the old chunks until a
  file is replaced. `FileIngest` reuses the embedding of any chunk whose input
  didn't change, so the cost is parsing, plus embedding what did.

  A sync still waiting is replaced by the re-chunking one (`:upgraded`); one
  already executing can't be, so its source comes back in `:busy` — run again
  once it is done. Running it again is harmless, but starts over.

  A Drive or Jira job stages one batch per run and snoozes until the next, so
  none outlives `Oban.Plugins.Lifeline`'s rescue; `checkpoint/2` records in its
  args what is left. A restart or a retry redoes at most one batch.
  """

  import Ecto.Query

  alias RetrievalNode.Ingest

  alias RetrievalNode.Ingest.Workers.{
    DriveSync,
    IssueSync,
    JiraSync,
    PullRequestSync,
    ReleaseSync
  }

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source

  @type summary :: %{
          enqueued: non_neg_integer(),
          upgraded: non_neg_integer(),
          busy: [String.t()]
        }

  @spec run() :: {:ok, summary()} | {:error, term()}
  def run do
    with {:ok, git} <- Ingest.force_full_resync_git_sources(),
         {:ok, prs} <- Source |> PullRequestSync.due() |> enqueue(PullRequestSync),
         {:ok, issues} <- Source |> IssueSync.due() |> enqueue(IssueSync),
         {:ok, releases} <- Source |> ReleaseSync.due() |> enqueue(ReleaseSync),
         {:ok, drive} <- Source |> where(source_type: :drive_folder) |> enqueue(DriveSync),
         {:ok, jira} <- Source |> where(source_type: :jira_project) |> enqueue(JiraSync) do
      all = [git, prs, issues, releases, drive, jira]

      {:ok,
       %{
         enqueued: Enum.sum_by(all, & &1.enqueued),
         upgraded: Enum.sum_by(all, & &1.upgraded),
         busy: all |> Enum.flat_map(& &1.busy) |> Enum.map(& &1.name) |> Enum.uniq()
       }}
    end
  end

  @doc """
  Records in a re-chunking sync job's args what is left to stage: everything
  from `from` on, or nothing (`nil`), which leaves a plain sync. Returns the
  updated job.
  """
  @spec checkpoint(Oban.Job.t(), String.t() | nil) :: Oban.Job.t()
  def checkpoint(%Oban.Job{args: args} = job, from) do
    args =
      if from,
        do: Map.put(args, "rechunk_from", from),
        else: Map.drop(args, ["rechunk", "rechunk_from"])

    {:ok, job} = Oban.update_job(job, %{args: args})
    job
  end

  @doc "What `run/0` did, for an operator."
  @spec describe(summary()) :: String.t()
  def describe(%{enqueued: enqueued, upgraded: upgraded, busy: busy}) do
    counts = "rechunk: #{enqueued} sync(s) enqueued, #{upgraded} waiting sync(s) upgraded."

    case busy do
      [] ->
        counts

      names ->
        counts <>
          "\nNot queued, a sync is running (run again once it is done): " <>
          Enum.join(names, ", ")
    end
  end

  defp enqueue(sources, worker) do
    from(s in sources, where: s.active == true and s.policy == :allow, order_by: s.name)
    |> Repo.all()
    |> Ingest.enqueue_resync(worker, %{"rechunk" => true})
  end
end
