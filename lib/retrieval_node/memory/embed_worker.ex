defmodule RetrievalNode.Memory.EmbedWorker do
  @moduledoc """
  Embeds one memory (`%{"id" => memory_id}`) and stores the vector. No
  liveness check: rows are never deleted, and a superseded row's vector is
  harmless because recall filters liveness.

  `Embedding.Unavailable` snoozes. Oban's basic engine refunds the attempt on a
  snooze (`inc: [attempt: -1]` in `Oban.Engines.Basic.snooze_job/3`), so an
  outage of any length never exhausts `max_attempts`; the delay backs off with
  the job's `"snoozed"` meta counter. `Embedding.Rejected` cancels the job and
  the memory stays keyword-only. Anything else raises into Oban's normal retry.
  """
  use Oban.Worker,
    queue: :memory_embed,
    max_attempts: 5,
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  import Ecto.Query

  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.{Rejected, Unavailable}
  alias RetrievalNode.Memory.Entry
  alias RetrievalNode.Repo

  @snooze_base_s 15
  @snooze_max_s 300

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}, meta: meta}) do
    case Repo.one(from e in Entry, where: e.id == ^id, select: e.text) do
      nil -> :ok
      text -> embed_and_store(id, text, Map.get(meta, "snoozed", 0))
    end
  end

  defp embed_and_store(id, text, snoozed) do
    vector = Embedding.embed(text)

    Repo.update_all(from(e in Entry, where: e.id == ^id), set: [embedding: Pgvector.new(vector)])
    :ok
  rescue
    _ in Unavailable ->
      {:snooze, min(@snooze_base_s * Integer.pow(2, min(snoozed, 8)), @snooze_max_s)}

    error in Rejected ->
      {:cancel, Exception.message(error)}
  end
end
