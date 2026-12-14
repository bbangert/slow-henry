defmodule RetrievalNode.Ingest.SourceOwnerTest do
  # async: false — shares the SQL sandbox with the SourceOwner GenServers this
  # module starts directly (a separate process, so it needs the shared-sandbox
  # mode DataCase gives `async: false` tests).
  use RetrievalNode.DataCase, async: false

  alias RetrievalNode.Chunking.PoisonImpl
  alias RetrievalNode.Embedding.SwitchableImpl
  alias RetrievalNode.Ingest.{PendingChunks, SourceOwner}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  setup do
    source = Repo.insert!(%Source{source_type: :git_repo, name: "app", identifier: "acme/app"})
    on_exit(fn -> SourceOwner.stop(source.id) end)
    %{source: source}
  end

  defp seed_raw(source, natural_key, path, content, opts \\ []) do
    content_hash =
      Keyword.get(opts, :content_hash, "h-#{System.unique_integer([:positive])}")

    {:ok, _} =
      PendingChunks.insert_raw_all([
        %{
          source: "git",
          source_id: source.id,
          source_type: "git_repo",
          repo: "acme/app",
          lang: "python",
          natural_key: natural_key,
          content_hash: content_hash,
          raw_content: content,
          metadata: %{"path" => path},
          force: Keyword.get(opts, :force, false)
        }
      ])

    Repo.one!(from p in PendingChunk, order_by: [desc: p.id], limit: 1)
  end

  defp seed_deletion(source, natural_key, path) do
    {:ok, _} =
      PendingChunks.insert_raw_all([
        %{
          source: "git",
          source_id: source.id,
          source_type: "git_repo",
          natural_key: natural_key,
          metadata: %{"path" => path},
          status: "deleted"
        }
      ])

    Repo.one!(from p in PendingChunk, order_by: [desc: p.id], limit: 1)
  end

  defp chunks_for(source, path) do
    Chunk
    |> where([c], c.source_id == ^source.id)
    |> where([c], fragment("?->>'path'", c.metadata) == ^path)
    |> Repo.all()
  end

  # --- 1. ordering: newest wins, force carries forward -----------------

  test "two queued versions of one file: only the newest is applied", %{source: source} do
    seed_raw(source, "repo:x:a.py", "a.py", "v1\n")
    seed_raw(source, "repo:x:a.py", "a.py", "v2\n")

    assert {:ok, stats} = SourceOwner.drain(source.id)
    assert stats.applied == 1
    assert stats.superseded == 1

    assert [chunk] = chunks_for(source, "a.py")
    assert chunk.content =~ "v2"
    assert Repo.aggregate(PendingChunk, :count, :id) == 0
  end

  test "a superseded row's force: true carries forward onto the kept row", %{source: source} do
    seed_raw(source, "repo:x:c.py", "c.py", "same content\n", content_hash: "stable-hash")
    assert {:ok, stats0} = SourceOwner.drain(source.id)
    assert stats0.applied == 1

    seed_raw(source, "repo:x:c.py", "c.py", "same content\n",
      content_hash: "stable-hash",
      force: true
    )

    seed_raw(source, "repo:x:c.py", "c.py", "same content\n", content_hash: "stable-hash")

    assert {:ok, stats} = SourceOwner.drain(source.id)
    assert stats.superseded == 1
    # force propagated from the superseded row: this re-applied instead of
    # taking the unchanged-content skip an unforced apply would have hit.
    # `drain/1`'s stats are cumulative since the owner started: 1 from the
    # first drain above + 1 from this pass.
    assert stats.applied == 2
    assert stats.skipped == 0
  end

  test "collapse is source-wide, not per-page: an older version spanning a page boundary is never applied",
       %{source: source} do
    # Fill a first page (@rows_per_pass = 50) with distinct files, then stage an
    # OLD version of a target file inside that page and a NEWER version well past
    # it. A per-page collapse would apply the old content first; the source-wide
    # collapse must drop it so only the newest is ever indexed.
    seed_raw(source, "repo:x:target.py", "target.py", "OLD CONTENT
", content_hash: "old")

    for n <- 1..60 do
      seed_raw(source, "repo:x:f#{n}.py", "f#{n}.py", "file #{n}
")
    end

    seed_raw(source, "repo:x:target.py", "target.py", "NEW CONTENT
", content_hash: "new")

    assert {:ok, _stats} = SourceOwner.drain(source.id)

    chunks = chunks_for(source, "target.py")
    assert length(chunks) == 1
    assert hd(chunks).content =~ "NEW CONTENT"
    refute hd(chunks).content =~ "OLD CONTENT"
    assert Repo.aggregate(PendingChunk, :count, :id) == 0
  end

  test "a merged force flag is persisted on the surviving row before superseded rows are deleted",
       %{source: source} do
    # A forced row superseded by a later plain row: collapse_source must write
    # force=true onto the survivor in the DB (not just an in-memory struct), so a
    # crash/retry can't lose the re-derive. Assert the persisted row directly.
    seed_raw(source, "repo:x:d.py", "d.py", "x
", content_hash: "h", force: true)
    seed_raw(source, "repo:x:d.py", "d.py", "x
", content_hash: "h")

    assert 1 = PendingChunks.collapse_source(source.id)

    [survivor] = Repo.all(PendingChunk)
    assert survivor.force == true
  end

  # --- 2. deletion / re-add ordering ------------------------------------

  test "deletion after content removes chunks; content after deletion re-indexes", %{
    source: source
  } do
    seed_raw(source, "repo:x:d.py", "d.py", "hello\n")
    assert {:ok, stats0} = SourceOwner.drain(source.id)
    assert stats0.applied == 1
    assert length(chunks_for(source, "d.py")) == 1

    # `drain/1`'s stats are cumulative since the owner started, so each
    # further call's `applied` keeps growing on top of stats0's.
    seed_deletion(source, "repo:x:d.py", "d.py")
    assert {:ok, stats1} = SourceOwner.drain(source.id)
    assert stats1.applied == 2
    assert chunks_for(source, "d.py") == []

    seed_raw(source, "repo:x:d.py", "d.py", "hello again\n")
    assert {:ok, stats2} = SourceOwner.drain(source.id)
    assert stats2.applied == 3
    assert [chunk] = chunks_for(source, "d.py")
    assert chunk.content =~ "hello again"
  end

  # --- 3. poison rows ----------------------------------------------------

  describe "poison rows" do
    setup do
      prev = Application.get_env(:retrieval_node, :chunking_impl)
      Application.put_env(:retrieval_node, :chunking_impl, PoisonImpl)
      on_exit(fn -> Application.put_env(:retrieval_node, :chunking_impl, prev) end)
      :ok
    end

    test "a poison row is marked and skipped; the rest of the queue still drains", %{
      source: source
    } do
      poison = seed_raw(source, "repo:x:bad.py", "bad.py", "POISON content\n")
      seed_raw(source, "repo:x:good.py", "good.py", "fine content\n")

      assert {:ok, stats} = SourceOwner.drain(source.id)
      assert stats.applied == 1
      assert stats.failed == 1

      assert chunks_for(source, "good.py") != []
      assert chunks_for(source, "bad.py") == []

      marked = PendingChunks.fetch!(poison.id)
      assert marked.attempts == 1
      assert marked.last_error =~ "boom"
      assert DateTime.compare(marked.retry_after, DateTime.utc_now()) == :gt
    end

    test "a throwing chunk impl is caught and marked, not crashing the owner", %{source: source} do
      throws = seed_raw(source, "repo:x:throws.py", "throws.py", "THROW content\n")
      seed_raw(source, "repo:x:ok.py", "ok.py", "fine content\n")

      assert {:ok, stats} = SourceOwner.drain(source.id)
      assert stats.applied == 1
      assert stats.failed == 1

      # The owner survived (drain returned) and the throwing row is a failure
      # marker, so its terminal give-up will later redact raw_content — the
      # throw path reaches the same handling as an error return, not a crash.
      marked = PendingChunks.fetch!(throws.id)
      assert marked.attempts == 1
      assert marked.last_error =~ "boom_throw"
    end

    test "after max_file_attempts marks, the row is excluded from drainable/2 and counted by failed_count/0",
         %{source: source} do
      poison = seed_raw(source, "repo:x:bad2.py", "bad2.py", "POISON content\n")

      Repo.update_all(from(p in PendingChunk, where: p.id == ^poison.id),
        set: [attempts: SourceOwner.max_file_attempts()]
      )

      assert PendingChunks.drainable(source.id) == []
      assert PendingChunks.failed_count() == 1
    end
  end

  # --- 4. crash + restart --------------------------------------------------

  test "owner crash mid-drain: restart re-applies without duplicates", %{source: source} do
    {:ok, pid1} =
      DynamicSupervisor.start_child(
        RetrievalNode.Ingest.SourceSupervisor,
        SourceOwner.child_spec(source.id)
      )

    # init/1 runs a first pass via handle_continue straight away. A sys call is
    # only handled after it returns, so the owner is idle before it is killed:
    # a :kill landing mid-query would take the shared sandbox connection down
    # with it (DBConnection.Holder dies), failing the drain below. Flaky
    # (CI's 8-core runner, ~1 in 25 local file runs) before this sync.
    _ = :sys.get_state(pid1)

    seed_raw(source, "repo:x:e.py", "e.py", "hello\n")
    seed_raw(source, "repo:x:f.py", "f.py", "world\n")

    ref = Process.monitor(pid1)
    Process.exit(pid1, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid1, :killed}

    assert {:ok, _stats} = SourceOwner.drain(source.id)

    new_pid = SourceOwner.whereis(source.id)
    assert is_pid(new_pid)
    assert new_pid != pid1

    assert length(chunks_for(source, "e.py")) == 1
    assert length(chunks_for(source, "f.py")) == 1
    assert Repo.aggregate(PendingChunk, :count, :id) == 0
  end

  # --- 5. concurrent notifies coalesce -------------------------------------

  describe "notify/1 coalescing" do
    setup do
      prev = Application.get_env(:retrieval_node, :source_owner_notify)
      Application.put_env(:retrieval_node, :source_owner_notify, true)
      on_exit(fn -> Application.put_env(:retrieval_node, :source_owner_notify, prev) end)
      :ok
    end

    test "5 concurrent notifies for the same source coalesce — every row applied once", %{
      source: source
    } do
      for n <- 1..5, do: seed_raw(source, "repo:x:file#{n}.py", "file#{n}.py", "content #{n}\n")

      1..5
      |> Enum.map(fn _ -> Task.async(fn -> SourceOwner.notify(source.id) end) end)
      |> Enum.each(&Task.await/1)

      assert {:ok, _stats} = SourceOwner.drain(source.id)

      assert is_pid(SourceOwner.whereis(source.id))

      for n <- 1..5 do
        assert length(chunks_for(source, "file#{n}.py")) == 1
      end

      assert Repo.aggregate(PendingChunk, :count, :id) == 0
    end
  end

  # --- 6. idle stop + restart -----------------------------------------------

  test "idle timeout stops the owner; a later drain starts a fresh one", %{source: source} do
    seed_raw(source, "repo:x:g.py", "g.py", "content\n")
    assert {:ok, _} = SourceOwner.drain(source.id)

    pid = SourceOwner.whereis(source.id)
    assert is_pid(pid)

    ref = Process.monitor(pid)
    send(pid, :timeout)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    refute SourceOwner.whereis(source.id)

    seed_raw(source, "repo:x:h.py", "h.py", "more content\n")
    assert {:ok, _} = SourceOwner.drain(source.id)

    new_pid = SourceOwner.whereis(source.id)
    assert is_pid(new_pid)
    assert new_pid != pid
    assert length(chunks_for(source, "h.py")) == 1
  end

  # --- 8. :timeout with drainable rows drains instead of stopping ----------

  test "handle_info(:timeout) with drainable rows drains instead of stopping", %{source: source} do
    {:ok, pid} =
      DynamicSupervisor.start_child(
        RetrievalNode.Ingest.SourceSupervisor,
        SourceOwner.child_spec(source.id)
      )

    # Ensure the owner's initial (empty-queue) continue-triggered pass has
    # already completed before seeding — otherwise that pass could race
    # ahead and consume the row below before the manual :timeout ever gets
    # processed, defeating the scenario this test exercises.
    assert {:ok, _stats} = GenServer.call(pid, :drain, :infinity)

    seed_raw(source, "repo:x:k.py", "k.py", "content\n")

    send(pid, :timeout)

    assert {:ok, _stats} = GenServer.call(pid, :drain, :infinity)
    assert Process.alive?(pid)
    assert length(chunks_for(source, "k.py")) == 1
  end

  # --- 7. embedding outage ---------------------------------------------------

  describe "embedding outage" do
    setup %{source: source} do
      prev = Application.get_env(:retrieval_node, :embedding_impl)
      Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)
      Application.put_env(:retrieval_node, :embedding_outage, true)
      Application.put_env(:retrieval_node, :embedding_probe, self())
      Application.put_env(:retrieval_node, :source_owner_retry_base_ms, 60_000)
      Application.put_env(:retrieval_node, :source_owner_retry_max_ms, 60_000)

      on_exit(fn ->
        SourceOwner.stop(source.id)
        Application.put_env(:retrieval_node, :embedding_impl, prev)

        for key <- [
              :embedding_outage,
              :embedding_probe,
              :source_owner_retry_base_ms,
              :source_owner_retry_max_ms
            ],
            do: Application.delete_env(:retrieval_node, key)
      end)

      :ok
    end

    defp wait_until(fun, tries \\ 200) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("condition not met in time")
        true -> Process.sleep(10) && wait_until(fun, tries - 1)
      end
    end

    defp seed_three(source) do
      for n <- 1..3, do: seed_raw(source, "repo:x:o#{n}.py", "o#{n}.py", "content #{n}\n")
    end

    test "drain returns paused; rows keep their attempts and content; later rows are not tried",
         %{source: source} do
      # Start the owner on an empty queue so its init pass doesn't also try a row.
      assert {:ok, _} = SourceOwner.drain(source.id)
      rows = seed_three(source)

      assert {:ok, stats} = SourceOwner.drain(source.id)
      assert stats.unavailable
      assert stats.applied == 0 and stats.failed == 0

      # Only the first row was attempted (one embed call for the whole pass).
      assert_received :embed_attempt
      refute_received :embed_attempt

      for row <- rows do
        fresh = PendingChunks.fetch!(row.id)
        assert fresh.attempts == 0
        assert fresh.raw_content == row.raw_content
        assert fresh.retry_after == nil
        assert fresh.last_error == nil
      end

      assert length(PendingChunks.drainable(source.id)) == 3
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
    end

    test "the scheduled retry applies the rows after recovery, with no notify", %{source: source} do
      Application.put_env(:retrieval_node, :source_owner_retry_base_ms, 10)
      Application.put_env(:retrieval_node, :source_owner_retry_max_ms, 10)
      seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)

      Application.put_env(:retrieval_node, :embedding_outage, false)
      wait_until(fn -> Repo.aggregate(PendingChunk, :count, :id) == 0 end)

      for n <- 1..3, do: assert(length(chunks_for(source, "o#{n}.py")) == 1)

      pid = SourceOwner.whereis(source.id)
      assert %{backoff_ms: nil, retry_timer: nil} = :sys.get_state(pid)
    end

    test "notifies and queued self-drains while paused run no pass and keep the one retry timer",
         %{source: source} do
      seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      pid = SourceOwner.whereis(source.id)
      %{retry_timer: ref, backoff_ms: backoff} = :sys.get_state(pid)
      assert is_reference(ref)
      flush_embed_attempts()

      for _ <- 1..20, do: GenServer.cast(pid, :notify)
      # A self-drain continuation left in the mailbox from before the pause.
      send(pid, :drain)

      assert %{retry_timer: ^ref, backoff_ms: ^backoff} = :sys.get_state(pid)
      assert is_integer(Process.read_timer(ref))
      refute_received :embed_attempt
    end

    test "each drain/1 while paused replaces the retry timer, never adds one", %{source: source} do
      seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      pid = SourceOwner.whereis(source.id)
      %{retry_timer: first} = :sys.get_state(pid)

      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      %{retry_timer: second} = :sys.get_state(pid)

      assert second != first
      assert Process.read_timer(first) == false
      assert is_integer(Process.read_timer(second))
    end

    test "a retry message from a cancelled timer is dropped", %{source: source} do
      seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      pid = SourceOwner.whereis(source.id)
      %{retry_timer: ref, backoff_ms: backoff} = :sys.get_state(pid)
      flush_embed_attempts()

      # What a timer that fired just before being cancelled leaves behind.
      send(pid, {:timeout, make_ref(), :retry})

      assert %{retry_timer: ^ref, backoff_ms: ^backoff} = :sys.get_state(pid)
      refute_received :embed_attempt
    end

    test "drain/1 resets the backoff after a successful page, then pauses from the base again",
         %{source: source} do
      Application.put_env(:retrieval_node, :source_owner_retry_base_ms, 1_000)
      Application.put_env(:retrieval_node, :source_owner_retry_max_ms, 60_000)
      # Start the owner on an empty queue so its init pass doesn't add a retry.
      assert {:ok, _} = SourceOwner.drain(source.id)
      seed_three(source)

      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      pid = SourceOwner.whereis(source.id)
      assert %{backoff_ms: 2_000} = :sys.get_state(pid)

      # A full first page (50 rows) embeds, then the backend goes away again on
      # the second page of the same drain/1 call.
      for n <- 4..60, do: seed_raw(source, "repo:x:o#{n}.py", "o#{n}.py", "content #{n}\n")
      Application.put_env(:retrieval_node, :embedding_outage, {:after, 50})

      assert {:ok, %{unavailable: true, applied: 50}} = SourceOwner.drain(source.id)
      assert %{backoff_ms: 1_000} = :sys.get_state(pid)
    end

    test "await_drained/1 is held while paused and answered once the owner has drained",
         %{source: source} do
      Application.put_env(:retrieval_node, :source_owner_retry_base_ms, 10)
      Application.put_env(:retrieval_node, :source_owner_retry_max_ms, 10)
      seed_three(source)

      waiter = Task.async(fn -> SourceOwner.await_drained(source.id) end)
      assert Task.yield(waiter, 150) == nil

      Application.put_env(:retrieval_node, :embedding_outage, false)

      assert {:ok, %{unavailable: false, applied: 3}} = Task.await(waiter, 2_000)
      assert Repo.aggregate(PendingChunk, :count, :id) == 0
    end

    test "drain/1 during the outage does not release a parked await_drained/1 caller",
         %{source: source} do
      seed_three(source)

      waiter = Task.async(fn -> SourceOwner.await_drained(source.id) end)
      assert Task.yield(waiter, 100) == nil

      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      assert Task.yield(waiter, 100) == nil

      Application.put_env(:retrieval_node, :embedding_outage, false)
      assert {:ok, %{unavailable: false, applied: 3}} = SourceOwner.drain(source.id)
      assert {:ok, %{unavailable: false, applied: 3}} = Task.await(waiter, 2_000)
    end

    test "a paused owner does not idle-stop", %{source: source} do
      seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      pid = SourceOwner.whereis(source.id)

      send(pid, :timeout)
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
      assert SourceOwner.whereis(source.id) == pid
    end

    test "an outage far longer than max_file_attempts never gives up on the row",
         %{source: source} do
      Application.put_env(:retrieval_node, :source_owner_retry_base_ms, 2)
      Application.put_env(:retrieval_node, :source_owner_retry_max_ms, 2)
      [row | _] = seed_three(source)
      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)

      # One attempt from drain plus more than max_file_attempts timer retries.
      for _ <- 1..(SourceOwner.max_file_attempts() + 2), do: assert_receive(:embed_attempt, 1_000)

      # The owner is still retrying every 2 ms, and a row's attempt is briefly
      # counted while a pass is in flight. Stop it (synchronous: the pass in
      # flight finishes) before reading the row.
      :ok = SourceOwner.stop(source.id)

      fresh = PendingChunks.fetch!(row.id)
      assert fresh.attempts == 0
      assert fresh.raw_content == row.raw_content
      assert PendingChunks.failed_count() == 0
    end

    test "a non-outage failure still spends an attempt", %{source: source} do
      prev = Application.get_env(:retrieval_node, :chunking_impl)
      Application.put_env(:retrieval_node, :chunking_impl, PoisonImpl)
      on_exit(fn -> Application.put_env(:retrieval_node, :chunking_impl, prev) end)
      Application.put_env(:retrieval_node, :embedding_outage, false)

      poison = seed_raw(source, "repo:x:p.py", "p.py", "POISON content\n")
      assert {:ok, %{failed: 1, unavailable: false}} = SourceOwner.drain(source.id)
      assert PendingChunks.fetch!(poison.id).attempts == 1
    end
  end

  defp flush_embed_attempts do
    receive do
      :embed_attempt -> flush_embed_attempts()
    after
      0 -> :ok
    end
  end
end
