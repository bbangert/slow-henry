defmodule RetrievalNode.Ingest.Workers.ReembedSync do
  @moduledoc """
  The queued half of `RetrievalNode.Embedding.Reembed`. A request job
  (`"source_name"`, nil for all sources) queues one job per source with stale
  chunks (`"source_id"`), which hands that source's work over and snoozes while
  a running sync keeps it from doing so.
  """
  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    unique: [
      period: :infinity,
      # Each kind of job carries only one of these.
      keys: [:source_id, :source_name],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias RetrievalNode.Embedding.Reembed

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => source_id}}), do: Reembed.hand_over(source_id)

  def perform(%Oban.Job{args: %{"source_name" => name}}) do
    Enum.each(Reembed.stale_source_ids(name), fn source_id ->
      {:ok, _job} = Oban.insert(new(%{"source_id" => source_id}))
    end)
  end
end
