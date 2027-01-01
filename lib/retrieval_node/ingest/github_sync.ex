defmodule RetrievalNode.Ingest.GitHubSync do
  @moduledoc """
  What the workers that index what GitHub holds beside a repository's code have in
  common (`Workers.PullRequestSync`, `Workers.IssueSync`, `Workers.ReleaseSync`).

  Each has an option in sources.toml, `key`, which is also its key in the source's
  cursor, and is an Oban worker of its own, so a long first read of one doesn't keep
  the others waiting. `Ingest.GitHubDocs` stages the documents and keeps the position.

  With the option off, a run stages the deletion of every document of the worker,
  without asking GitHub. `due/2` keeps selecting a source until none is left, so
  turning it off while a sync is running is not lost.

  `args["rechunk"]` (`Ingest.Rechunk`) fetches everything again and stages it with
  `force: true`. It is moved into the cursor first, so a retry doesn't start over.

  A run is bounded by pages, then snoozes, and is killed after 18 minutes, before
  Lifeline (20) would start a second one beside it. Every page is saved.
  """

  import Ecto.Query

  require Logger

  alias RetrievalNode.GitHub
  alias RetrievalNode.Ingest.{GitHubDocs, Rechunk}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}

  @doc "Of the git sources in `query`, those with documents of `key` to sync or to remove."
  @spec due(Ecto.Queryable.t(), String.t()) :: Ecto.Query.t()
  def due(query, key) do
    from s in query,
      left_join: st in SyncState,
      on: st.source_id == s.id,
      where: s.source_type == :git_repo,
      where:
        fragment("? @> ?", s.config, ^%{key => true}) or
          fragment("jsonb_exists(?, ?)", st.cursor, ^key)
  end

  @doc """
  The job of `worker` that syncs a source now. One that waits, perhaps hours for a rate
  limit, is brought forward: the option may be off since, and removing needs no request.
  """
  @spec now(module(), Ecto.UUID.t()) :: Oban.Job.changeset()
  def now(worker, source_id) do
    replace = [scheduled: [:scheduled_at], retryable: [:scheduled_at]]
    worker.new(%{"source_id" => source_id}, scheduled_at: DateTime.utc_now(), replace: replace)
  end

  @doc "How long a run may take."
  @spec timeout() :: pos_integer()
  def timeout, do: :timer.minutes(18)

  @doc "A minute, the least GitHub asks for after a rate limit that names no time, doubling."
  @spec backoff(Oban.Job.t()) :: pos_integer()
  def backoff(%Oban.Job{attempt: attempt}), do: 60 * 2 ** (attempt - 1)

  @doc """
  Runs a sync job: `sync` gets the source and its `{owner, name}` on GitHub, unless
  there is nothing to sync, or only something to remove (the documents of `kind`).
  """
  @spec perform(Oban.Job.t(), String.t(), String.t(), (Source.t(), {String.t(), String.t()} ->
                                                         result)) ::
          result | :ok | {:cancel, term()}
        when result: term()
  def perform(%Oban.Job{args: %{"source_id" => source_id}} = job, key, kind, sync) do
    source = Repo.get!(Source, source_id)
    repo = GitHub.repo(source.identifier)

    cond do
      not Source.syncable?(source) ->
        Logger.info("source=#{source.name} not syncable (inactive or denied); cancelling sync")
        {:cancel, :ineligible}

      (source.config || %{})[key] != true ->
        GitHubDocs.purge!(source, kind, key)

      is_nil(repo) ->
        {:cancel, :not_on_github}

      true ->
        if job.args["rechunk"] do
          GitHubDocs.rechunk!(source, key)
          Rechunk.checkpoint(job, nil)
        end

        source |> sync.(repo) |> report(source, key)
    end
  end

  # Retrying can't help until someone connects an App or sets a token.
  defp report({:error, {:not_configured, vars} = reason}, source, key) do
    warn(
      source,
      key,
      "credentials missing, connect a GitHub App on the settings page or " <>
        "set #{Enum.join(vars, ", ")}"
    )

    {:cancel, reason}
  end

  defp report({:error, {:github_access, message}} = error, source, key) do
    warn(source, key, message)
    error
  end

  defp report(result, _source, _key), do: result

  defp warn(source, key, message) do
    what = String.replace(key, "_", " ")
    Logger.warning("source=#{source.name} #{what} not synced: #{message}")
  end
end
