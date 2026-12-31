defmodule Mix.Tasks.Rn.Reembed do
  @shortdoc "Re-embeds the chunks that are not on the configured embedding profile"

  @moduledoc """
  Re-embeds every chunk that is not on the configured embedding profile (see
  `RetrievalNode.Embedding.Reembed`). Run it after switching to an embedding
  backend or model with another profile.

      mix rn.reembed                  # every source with stale chunks
      mix rn.reembed --source naboo   # one source, by name
      mix rn.reembed --status         # chunks per profile; queues nothing

  This task only queues a job. Like `mix rn.graph.backfill` it boots with no
  queues and no models; the work happens on the node running ingest (the dev
  server, or production), with that node's embedding configuration.

  In a release, use `RetrievalNode.Release.reembed/1`.
  """

  use Mix.Task

  alias Mix.Tasks.Rn.Seed
  alias RetrievalNode.Embedding.Reembed

  @switches [source: :string, status: :boolean]

  # run/1 ends in System.halt/1: the booted tree would keep the VM alive.
  @spec run([binary()]) :: no_return()
  @impl Mix.Task
  def run(args) do
    case parse_args(args) do
      {:ok, opts} ->
        Seed.boot()

        if opts[:status] do
          Mix.shell().info(Reembed.status_report())
        else
          Mix.shell().info(Reembed.describe(Reembed.request(opts[:source])))
        end

        System.halt(0)

      :error ->
        # Before boot: a mistyped flag must not fall through to a re-embed.
        Mix.raise("usage: mix rn.reembed [--source NAME] [--status]")
    end
  end

  @doc false
  @spec parse_args([binary()]) :: {:ok, keyword()} | :error
  def parse_args(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} -> {:ok, opts}
      _ -> :error
    end
  end
end
