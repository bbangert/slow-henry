defmodule Mix.Tasks.Rn.Rechunk do
  @shortdoc "Re-chunks already indexed content after a chunker change"

  @moduledoc """
  Enqueues one sync per active source that stages everything it has again, so
  that already indexed files are re-chunked by the current chunker — see
  `RetrievalNode.Ingest.Rechunk`. The running server's Oban does the work;
  this task only enqueues, and is safe to run while the server is ingesting.

      mix rn.rechunk

  Watch progress with `mix rn.graph.backfill --status`. A source listed as busy
  had a sync running: run the task again once it is done.
  """

  use Mix.Task

  alias Mix.Tasks.Rn.Seed
  alias RetrievalNode.Release

  @spec run([binary()]) :: no_return()
  @impl Mix.Task
  def run(args) do
    parse_args!(args)

    # Same boot as rn.seed: Repo + Oban insert path only, no queues, no model.
    Seed.boot()
    Release.enqueue_rechunk()

    System.halt(0)
  end

  @doc false
  @spec parse_args!([binary()]) :: :ok
  def parse_args!([]), do: :ok
  def parse_args!(args), do: Mix.raise("unexpected argument(s): #{Enum.join(args, " ")}")
end
