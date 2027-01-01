defmodule RetrievalNode.Release do
  @moduledoc """
  Release tasks (migrations, applying `sources.toml`, re-embedding,
  re-chunking) that run without Mix.

  Mix isn't available in a `mix release` build, so this is the entrypoint
  ops invokes from the release script instead of `mix ecto.migrate`:

      bin/retrieval_node eval "RetrievalNode.Release.migrate()"

  See `scripts/deploy.sh` (runs this between the symlink switch and
  `systemctl restart`), `rel/overlays/bin/docker-entrypoint` (container boot)
  and `deploy/README.md`.
  """

  alias RetrievalNode.Embedding.Reembed
  alias RetrievalNode.Ingest.Rechunk
  alias RetrievalNode.SourcesFile

  @app :retrieval_node

  @spec migrate() :: :ok
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
    :ok
  end

  @doc """
  `mix rn.sources` for a release: boots the app without queues, models or an
  HTTP listener, then aligns the `sources` table with the file at `path`.

      bin/retrieval_node eval "RetrievalNode.Release.apply_sources()"

  Raises on any error. Meant for a short-lived `eval` VM only: it overrides
  application env before starting the app.
  """
  @spec apply_sources(Path.t()) :: :ok
  def apply_sources(path \\ SourcesFile.default_path()) do
    start_admin_app()
    sync_sources(path)
  end

  @doc """
  `mix rn.reembed` for a release (see `RetrievalNode.Embedding.Reembed`): queues
  the re-embed of every source with stale chunks, or of the one named. The
  running server does the work.

      bin/retrieval_node eval "RetrievalNode.Release.reembed()"
      bin/retrieval_node eval "RetrievalNode.Release.reembed_status()"
  """
  @spec reembed(String.t() | nil) :: :ok
  def reembed(source_name \\ nil) do
    start_admin_app()
    source_name |> Reembed.request!() |> IO.puts()
  end

  @doc "`mix rn.reembed --status` for a release."
  @spec reembed_status() :: :ok
  def reembed_status do
    start_admin_app()
    IO.puts(Reembed.status_report())
  end

  defp start_admin_app do
    load_app()
    disable_background_work()
    disable_server()
    {:ok, _} = Application.ensure_all_started(@app)
  end

  @doc """
  The part of `apply_sources/1` after boot: load, apply, print one line per
  change. Requires a running Repo and Oban.
  """
  @spec sync_sources(Path.t()) :: :ok
  def sync_sources(path) do
    with {:ok, [_ | _] = entries} <- SourcesFile.load(path),
         {:ok, changes} <- SourcesFile.apply(entries) do
      IO.puts("#{path}: #{length(entries)} source(s)")
      Enum.each(changes, &IO.puts(SourcesFile.describe_change(&1)))
    else
      # As in SourcesFile.Watcher: an emptied file doesn't deactivate everything.
      {:ok, []} -> IO.puts("#{path}: no sources in it, nothing changed")
      {:error, message} -> raise "could not apply #{path}: #{message}"
    end
  end

  @doc """
  `mix rn.rechunk` for a release: after a chunker change, enqueue the syncs
  that re-stage what is already indexed (`Ingest.Rechunk`). The running server
  does the work.

      bin/retrieval_node eval "RetrievalNode.Release.rechunk()"

  Raises on any error. Like `apply_sources/1`, meant for a short-lived `eval`
  VM only.
  """
  @spec rechunk() :: :ok
  def rechunk do
    start_admin_app()
    enqueue_rechunk()
  end

  @doc "The part of `rechunk/0` after boot. Requires a running Repo and Oban."
  @spec enqueue_rechunk() :: :ok
  def enqueue_rechunk do
    case Rechunk.run() do
      {:ok, summary} -> IO.puts(Rechunk.describe(summary))
      {:error, reason} -> raise "could not enqueue the re-chunk: #{inspect(reason)}"
    end
  end

  # For short-lived admin VMs (also `Mix.Tasks.Rn.Seed.boot/0`): no model load,
  # and an Oban that can insert jobs but never claims one — a job claimed here
  # would die with the VM, e.g. leaving a half-cloned mirror.
  @doc false
  @spec disable_background_work() :: :ok
  def disable_background_work do
    Application.put_env(@app, :embedding_serving_start, false)
    Application.put_env(@app, :reranking_serving_start, false)

    oban_config = Application.get_env(@app, Oban, [])
    Application.put_env(@app, Oban, Keyword.merge(oban_config, queues: [], plugins: []))
  end

  # PHX_SERVER (set in the container image) would otherwise make the admin VM
  # bind the port the real server needs.
  defp disable_server do
    endpoint = Application.get_env(@app, RetrievalNodeWeb.Endpoint, [])

    Application.put_env(
      @app,
      RetrievalNodeWeb.Endpoint,
      Keyword.put(endpoint, :server, false)
    )
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.load(@app)
  end
end
