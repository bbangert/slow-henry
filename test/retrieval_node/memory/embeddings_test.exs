defmodule RetrievalNode.Memory.EmbeddingsTest do
  # async: false: embedding impl/outage/delay are global app env, and Oban
  # (manual mode) shares the sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Embedding.{StubImpl, SwitchableImpl}
  alias RetrievalNode.Ingest.Workers.SyncScheduler
  alias RetrievalNode.Inventory
  alias RetrievalNode.Memory
  alias RetrievalNode.Memory.{Caller, EmbedWorker, Entry, Query}

  # English stop words only: the keyword leg cannot match them, but the stub
  # embeds identical text identically, so the same text as the query is a
  # vector-only hit.
  @semantic "the of and to a"

  setup do
    prev = Application.get_env(:retrieval_node, :embedding_impl)
    Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :embedding_impl, prev)

      for key <- [:embedding_outage, :embedding_delay_ms, :memory_recall_embed_timeout_ms],
          do: Application.delete_env(:retrieval_node, key)
    end)

    {:ok, caller} = Caller.new("board-a", "task-1")
    %{caller: caller}
  end

  defp remember!(caller, text, extra \\ %{}) do
    {:ok, %{id: id}} =
      Memory.remember(caller, Map.merge(%{"kind" => "fact", "text" => text}, extra))

    id
  end

  defp set_embedding(id, text) do
    vector = Pgvector.new(StubImpl.embed(text))
    Repo.update_all(from(e in Entry, where: e.id == ^id), set: [embedding: vector])
  end

  defp embed!(id), do: :ok = perform_job(EmbedWorker, %{"id" => id})

  defp recall_ids(query, extra \\ %{}) do
    {:ok, rows} = Memory.recall(Map.merge(%{"query" => query}, extra))
    Enum.map(rows, & &1.id)
  end

  describe "remember/2 and forget/2 jobs" do
    test "remember enqueues exactly one embed job and reports embedded: false", %{caller: c} do
      assert {:ok, %{id: id, embedded: false}} =
               Memory.remember(c, %{"kind" => "fact", "text" => "one"})

      assert [job] = all_enqueued(queue: :memory_embed)
      assert job.worker == "RetrievalNode.Memory.EmbedWorker"
      assert job.args == %{"id" => id}
    end

    test "the job is rolled back with the insert", %{caller: c} do
      Repo.transaction(fn ->
        remember!(c, "doomed")
        Repo.rollback(:abort)
      end)

      refute_enqueued(queue: :memory_embed)
      assert Repo.aggregate(Entry, :count) == 0
    end

    test "a rejected remember enqueues nothing", %{caller: c} do
      assert {:error, :reserved_kind} =
               Memory.remember(c, %{"kind" => "tombstone", "text" => "x"})

      refute_enqueued(queue: :memory_embed)
    end

    test "forget's tombstone is not embedded", %{caller: c} do
      id = remember!(c, "forgettable")
      assert {:ok, _} = Memory.forget(c, %{"id" => id, "reason" => "stale"})
      assert [job] = all_enqueued(queue: :memory_embed)
      assert job.args == %{"id" => id}
    end
  end

  describe "recall with a vector leg" do
    test "finds a memory that only matches semantically once it is embedded", %{caller: c} do
      id = remember!(c, @semantic)
      assert recall_ids(@semantic) == []
      embed!(id)
      assert recall_ids(@semantic) == [id]
    end

    test "fuses keyword-only and vector-only hits by RRF, ties to the newer id", %{caller: c} do
      # keyword leg for "kettle" is [keyword_only]; the vector leg is
      # [vector_only] because only its vector is set (to the query's own).
      keyword_only = remember!(c, "kettle boils quickly")
      vector_only = remember!(c, "unrelated words")
      set_embedding(vector_only, "kettle")

      assert {:ok, [first, second]} = Memory.recall(%{"query" => "kettle"})
      assert {first.id, second.id} == {vector_only, keyword_only}
      assert_in_delta first.score, 1 / 61, 1.0e-12
      assert first.score == second.score

      # a hit in both lists outranks either single-list hit.
      both = remember!(c, "kettle")
      embed!(both)
      assert [^both, ^vector_only, ^keyword_only] = recall_ids("kettle")

      # the older id loses the tie.
      older_vector = remember!(c, "also unrelated")
      set_embedding(older_vector, "teapot")
      newer_keyword = remember!(c, "teapot whistles")
      assert [^newer_keyword, ^older_vector | _] = recall_ids("teapot")
    end

    test "the scope filter applies to the vector leg", %{caller: c} do
      a = remember!(c, @semantic, %{"scope" => "dev-a"})
      b = remember!(c, @semantic, %{"scope" => "dev-b"})
      embed!(a)
      embed!(b)

      assert recall_ids(@semantic, %{"scope" => "dev-a"}) == [a]
      assert Enum.sort(recall_ids(@semantic)) == [a, b]
    end

    test "superseded rows and tombstones never come back", %{caller: c} do
      old = remember!(c, @semantic)
      new = remember!(c, @semantic)
      keep = remember!(c, @semantic)
      embed!(old)
      embed!(new)
      embed!(keep)

      {:ok, %{tombstone: tombstone}} =
        Memory.forget(c, %{"id" => old, "reason" => "dup", "replaced_by" => new})

      # tombstones carry text of the reason; embed it directly to prove the filter.
      embed!(tombstone)

      assert Enum.sort(recall_ids(@semantic)) == Enum.sort([new, keep])
    end

    test "an embedding outage returns the keyword results and logs once", %{caller: c} do
      id = remember!(c, "kettle boils quickly")
      Application.put_env(:retrieval_node, :embedding_outage, true)

      log = capture_log(fn -> assert recall_ids("kettle") == [id] end)
      assert [_] = Regex.scan(~r/memory recall is keyword-only/, log)
      assert log =~ "test outage"
    end

    test "a slow embed falls back to keyword results at the deadline", %{caller: c} do
      id = remember!(c, "kettle boils quickly")
      Application.put_env(:retrieval_node, :embedding_delay_ms, 5_000)
      Application.put_env(:retrieval_node, :memory_recall_embed_timeout_ms, 50)

      log =
        capture_log(fn ->
          {micros, ids} = :timer.tc(fn -> recall_ids("kettle") end)
          assert ids == [id]
          assert micros < 1_000_000
        end)

      assert log =~ "no embedding within 50ms"
    end

    test "the embed budget counts from launch, not from when the keyword query ends" do
      # The embed takes 300 ms against a 200 ms budget, and 150 ms of it has
      # already gone (as if on the keyword query): only 50 ms may be waited.
      task = Task.async(fn -> Process.sleep(300) && {:ok, [0.0]} end)
      deadline = System.monotonic_time(:millisecond) + 200
      Process.sleep(150)

      log =
        capture_log(fn ->
          {micros, result} = :timer.tc(fn -> Query.await_embedding(task, deadline, 200) end)
          assert result == nil
          assert micros < 120_000
        end)

      assert log =~ "no embedding within 200ms"
    end

    test "a crashing embedder does not crash the caller", %{caller: c} do
      id = remember!(c, "kettle boils quickly")
      Application.put_env(:retrieval_node, :embedding_impl, RetrievalNode.Embedding.FailingImpl)

      log = capture_log(fn -> assert recall_ids("kettle") == [id] end)
      assert log =~ "embed task exited"
      assert log =~ "embedding exploded"
    end
  end

  describe "enqueue_missing_embeddings/0" do
    test "enqueues only live rows with no vector, and is idempotent", %{caller: c} do
      embedded = remember!(c, "has a vector")
      missing = remember!(c, "needs a vector")
      superseded = remember!(c, "old")
      embed!(embedded)
      {:ok, %{tombstone: tombstone}} = Memory.forget(c, %{"id" => superseded, "reason" => "x"})
      Repo.delete_all(Oban.Job)

      assert Memory.enqueue_missing_embeddings() == 1
      assert [%{args: %{"id" => ^missing}}] = all_enqueued(queue: :memory_embed)
      assert Memory.enqueue_missing_embeddings() == 0
      refute_enqueued(worker: EmbedWorker, args: %{"id" => tombstone})
      assert length(all_enqueued(queue: :memory_embed)) == 1
    end
  end

  describe "Inventory.job_summary/1" do
    test "ignores memory_embed jobs", %{caller: c} do
      remember!(c, "queued")
      assert Inventory.job_summary() == %{counts: %{}, errored: []}

      Repo.update_all(Oban.Job, set: [errors: [%{"error" => "boom"}]])
      assert %{errored: []} = Inventory.job_summary()

      %{}
      |> SyncScheduler.new()
      |> Oban.insert!()

      assert %{counts: %{"available" => 1}} = Inventory.job_summary()
    end
  end
end
