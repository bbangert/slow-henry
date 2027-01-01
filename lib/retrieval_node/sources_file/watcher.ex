defmodule RetrievalNode.SourcesFile.Watcher do
  @moduledoc """
  Applies `sources.toml` soon after the server has started, and again whenever its
  content changes, so that an edit needs no restart.

  Runs only where the operator named the file (`SOURCES_FILE`, which the container's
  entrypoint sets; `config :retrieval_node, :sources_watch, path`) and only on the VM that
  does the ingest work, not in admin commands. In the container the entrypoint has
  applied the file before the server starts, and a file that can't be applied stops
  it there. The first check here then finds nothing to change.

  Within the server this process is the only one that applies the file, one version
  after the other, and the only one that writes it (`save/2`, for the page that edits
  it).

  ## What is not applied

  A version is applied once two checks in a row have read the same bytes, as an
  editor may be writing it just then. A file that is missing, invalid or without any
  source changes nothing: an empty one is more likely a mistake than the wish to deactivate
  everything, for which there is `active = false`. The reason is logged once and told
  by `status/0`, and the file is tried again at every check, until it can be applied.

  Changes made to the sources in another way (`mix rn.seed`) stay until the file
  changes or the server restarts.
  """
  use GenServer

  alias RetrievalNode.Ingest
  alias RetrievalNode.SourcesFile
  alias RetrievalNode.SourcesFile.Editor

  require Logger

  @interval_ms :timer.seconds(10)
  @save_ms :timer.seconds(60)

  @typedoc "`error` is why the file, as it is now, is not applied."
  @type status :: %{
          path: Path.t(),
          applied_at: DateTime.t() | nil,
          error: String.t() | nil
        }

  @doc "The file to watch on this VM, nil for none."
  @spec path() :: Path.t() | nil
  def path do
    if Ingest.Supervisor.running_ingest_queues?(),
      do: Application.get_env(:retrieval_node, :sources_watch)
  end

  @doc "Options: `:path`, and `:interval_ms` between two checks."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  What became of the file; nil when none is watched. Read from a table that only this
  process writes, so a page never waits for a file that is being applied.
  """
  @spec status() :: status() | nil
  def status do
    case :ets.lookup(__MODULE__, :status) do
      [{:status, status}] -> status
      # The process is just starting.
      [] -> nil
    end
  rescue
    # No such table.
    ArgumentError -> nil
  end

  @doc """
  Writes `document` to the file (see `SourcesFile.Editor`) and applies it at once. An
  error means that nothing was written; `:not_applied` that it was, and why the sources
  are still as before. That is tried again like after any other change.
  """
  @spec save(Editor.document(), Editor.version()) ::
          :ok | {:not_applied, String.t()} | {:error, :changed | :not_watched | String.t()}
  def save(document, version) do
    # A function, which a failed call's exit reason doesn't show the content of.
    GenServer.call(__MODULE__, {:save, fn -> {document, version} end}, @save_ms)
  catch
    :exit, {:noproc, _call} -> {:error, :not_watched}
  end

  @impl true
  def init(opts) do
    state = %{
      path: Keyword.fetch!(opts, :path),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      # Hashes of what the last check read, and of what was applied last.
      seen: nil,
      applied: nil,
      applied_at: nil,
      error: nil
    }

    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, publish(state), {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, state |> check() |> publish()}

  @impl true
  def handle_info(:check, state), do: {:noreply, state |> check() |> publish()}

  @impl true
  def handle_call({:save, request}, _from, state) do
    {document, version} = request.()

    case Editor.save(state.path, document, version) do
      {:ok, body} ->
        hash = :crypto.hash(:sha256, body)
        state = publish(apply_version(%{state | seen: hash}, hash, body))
        {:reply, if(state.error, do: {:not_applied, state.error}, else: :ok), state}

      error ->
        {:reply, error, state}
    end
  end

  defp publish(state) do
    :ets.insert(__MODULE__, {:status, Map.take(state, [:path, :applied_at, :error])})
    state
  end

  defp check(state) do
    Process.send_after(self(), :check, state.interval_ms)

    case SourcesFile.read(state.path) do
      {:ok, body} -> changed(state, :crypto.hash(:sha256, body), body)
      {:error, reason} -> failed(%{state | seen: nil}, reason)
    end
  end

  # Put back to what is applied already, a bad version is no longer a problem.
  defp changed(%{applied: hash} = state, hash, _body), do: %{state | seen: hash, error: nil}
  defp changed(%{seen: hash} = state, hash, body), do: apply_version(state, hash, body)
  defp changed(state, hash, _body), do: %{state | seen: hash}

  defp apply_version(state, hash, body) do
    with {:ok, entries} <- SourcesFile.decode(state.path, body),
         {:ok, changes} <- SourcesFile.apply(entries) do
      log(state.path, Enum.reject(changes, &match?({:unchanged, _source}, &1)))
      %{state | applied: hash, applied_at: DateTime.utc_now(), error: nil}
    else
      {:error, reason} -> failed(state, reason)
    end
  end

  defp log(_path, []), do: :ok

  defp log(path, changes) do
    lines = Enum.map_join(changes, "\n", &("  " <> SourcesFile.describe_change(&1)))
    Logger.info("#{path} applied:\n#{lines}")
  end

  # Logged when it is news, not at every check.
  defp failed(%{error: reason} = state, reason), do: state

  defp failed(state, reason) do
    Logger.warning("sources left as they are: #{reason}")
    %{state | error: reason}
  end
end
