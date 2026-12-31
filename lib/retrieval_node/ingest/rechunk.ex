defmodule RetrievalNode.Ingest.Rechunk do
  @moduledoc """
  Re-chunks what is already indexed, after a chunker change.

  A sync only stages what changed at the origin, and `FileIngest` skips a file
  whose content hash hasn't, so an unchanged file keeps its old chunks for
  good. `run/0` enqueues one sync per syncable source that stages everything
  again with `force: true`:

    * git: a full `RepoSync` (`"full" => true`), every file at `HEAD`, each
      with the language the current mapping gives it;
    * Drive and Jira: `DriveSync`/`JiraSync` with `"rechunk" => true`, every
      document or issue the source holds, fetched again from the origin.

  Nothing here writes chunks: the rows go through `pending_chunks` and each
  source's `SourceOwner` applies them like any sync's, so it is safe while the
  server is ingesting and search keeps answering from the old chunks until a
  file is replaced. `FileIngest` reuses the embedding of any chunk whose input
  didn't change, so the cost is parsing, plus embedding what did.

  A sync still waiting is replaced by the re-chunking one (`:upgraded`); one
  already executing can't be, so its source comes back in `:busy` — run again
  once it is done. Running twice is harmless.

  A Drive or Jira job that runs again (rate limit, failed fetch) doesn't start
  over: `checkpoint/3` records in its args what is left.
  """

  import Ecto.Query

  alias RetrievalNode.Ingest
  alias RetrievalNode.Ingest.Workers.{DriveSync, JiraSync}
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
         {:ok, drive} <- enqueue(:drive_folder, DriveSync),
         {:ok, jira} <- enqueue(:jira_project, JiraSync) do
      {:ok,
       %{
         enqueued: git.enqueued + drive.enqueued + jira.enqueued,
         upgraded: git.upgraded + drive.upgraded + jira.upgraded,
         busy: Enum.map(git.busy ++ drive.busy ++ jira.busy, & &1.name)
       }}
    end
  end

  @doc """
  Returns a re-chunking sync job's `result`, first recording in its args what a
  re-run still has to stage: from `from` on, or nothing (`nil`), which leaves a
  plain sync.
  """
  @spec checkpoint(Oban.Job.t(), String.t() | nil, result) :: result
        when result: Oban.Worker.result()
  def checkpoint(_job, _from, :ok), do: :ok

  def checkpoint(%Oban.Job{args: args} = job, from, result) do
    args =
      if from,
        do: Map.put(args, "rechunk_from", from),
        else: Map.drop(args, ["rechunk", "rechunk_from"])

    {:ok, _job} = Oban.update_job(job, %{args: args})
    result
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

  defp enqueue(source_type, worker) do
    from(s in Source,
      where: s.source_type == ^source_type and s.active == true and s.policy == :allow,
      order_by: s.name
    )
    |> Repo.all()
    |> Ingest.enqueue_resync(worker, %{"rechunk" => true})
  end
end
