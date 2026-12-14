defmodule Mix.Tasks.Rn.Memory.EmbedBackfill do
  @shortdoc "Enqueues embedding jobs for live memories that have no vector"

  @moduledoc """
  Enqueues a `Memory.EmbedWorker` job for every live, non-tombstone memory whose
  embedding is null. Idempotent: jobs are unique per memory id.

  This task only enqueues. It boots like `mix rn.seed` (no queues, no plugins),
  so the `memory_embed` jobs run on whichever node runs Oban queues (the dev
  server or production), not here.

      mix rn.memory.embed_backfill
  """
  use Mix.Task

  alias Mix.Tasks.Rn.Seed
  alias RetrievalNode.Memory

  @spec run([binary()]) :: no_return()
  @impl Mix.Task
  def run(_args) do
    Seed.boot()
    Mix.shell().info("Enqueued #{Memory.enqueue_missing_embeddings()} memory embed job(s).")
    System.halt(0)
  end
end
