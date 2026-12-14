defmodule RetrievalNode.Memory.EmbedWorkerTest do
  # async: false: the embedding outage switch is global app env, and drain_queue
  # shares the sandbox with the application's manual-mode Oban.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  alias RetrievalNode.Embedding.{FailingImpl, SwitchableImpl}
  alias RetrievalNode.Memory
  alias RetrievalNode.Memory.{Caller, EmbedWorker, Entry}

  setup do
    prev = Application.get_env(:retrieval_node, :embedding_impl)
    Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :embedding_impl, prev)
      Application.delete_env(:retrieval_node, :embedding_outage)
      Application.delete_env(:retrieval_node, :embedding_failure)
    end)

    {:ok, caller} = Caller.new("board-a", "task-1")
    {:ok, %{id: id}} = Memory.remember(caller, %{"kind" => "fact", "text" => "kettle boils"})
    %{id: id}
  end

  defp embedding(id) do
    Repo.one(from e in Entry, where: e.id == ^id, select: type(e.embedding, Pgvector.Ecto.Vector))
  end

  test "writes a 384-dim vector", %{id: id} do
    assert is_nil(embedding(id))
    assert :ok = perform_job(EmbedWorker, %{"id" => id})
    assert %Pgvector{} = vector = embedding(id)
    assert length(Pgvector.to_list(vector)) == 384
  end

  test "a missing memory is a no-op" do
    assert :ok = perform_job(EmbedWorker, %{"id" => -1})
  end

  test "an outage snoozes", %{id: id} do
    Application.put_env(:retrieval_node, :embedding_outage, true)
    assert {:snooze, seconds} = perform_job(EmbedWorker, %{"id" => id})
    assert seconds > 0
    assert is_nil(embedding(id))
  end

  test "an outage longer than max_attempts never exhausts the job", %{id: id} do
    Application.put_env(:retrieval_node, :embedding_outage, true)
    max = EmbedWorker.__opts__()[:max_attempts]

    for _ <- 1..(max + 2) do
      Oban.drain_queue(queue: :memory_embed, with_scheduled: true, with_recursion: false)
    end

    job = Repo.one!(from j in Oban.Job, where: j.queue == "memory_embed")
    assert job.state == "scheduled"
    assert job.attempt == 0
    assert job.meta["snoozed"] == max + 2

    Application.put_env(:retrieval_node, :embedding_outage, false)
    Oban.drain_queue(queue: :memory_embed, with_scheduled: true)
    assert Repo.reload!(job).state == "completed"
    assert embedding(id)
  end

  test "a rejected input is cancelled and stays keyword-only", %{id: id} do
    Application.put_env(:retrieval_node, :embedding_impl, FailingImpl)
    Application.put_env(:retrieval_node, :embedding_failure, :rejected)
    assert {:cancel, message} = perform_job(EmbedWorker, %{"id" => id})
    assert message =~ "too_long"

    Oban.drain_queue(queue: :memory_embed)
    assert Repo.one!(from j in Oban.Job, where: j.queue == "memory_embed").state == "cancelled"
    assert is_nil(embedding(id))
  end

  test "another failure raises into Oban's retry", %{id: id} do
    Application.put_env(:retrieval_node, :embedding_impl, FailingImpl)
    assert_raise RuntimeError, fn -> perform_job(EmbedWorker, %{"id" => id}) end
  end
end
