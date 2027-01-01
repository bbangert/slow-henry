defmodule RetrievalNode.Embedding.ReembedTest do
  # async: false — sets application env and starts SourceOwner processes that
  # share the SQL sandbox.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  alias Mix.Tasks.Rn.Reembed, as: ReembedTask
  alias RetrievalNode.Chunking.EmbedText
  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.{LlamaCppSidecarImpl, NxServingImpl, Reembed, StubImpl}
  alias RetrievalNode.Embedding.SwitchableImpl
  alias RetrievalNode.Ingest.{PendingChunks, SourceOwner}

  alias RetrievalNode.Ingest.Workers.{
    IssueSync,
    PullRequestSync,
    ReembedSync,
    ReleaseSync,
    RepoSync
  }

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @other "test:another-space:384"

  setup do
    prev_impl = Application.get_env(:retrieval_node, :embedding_impl)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :embedding_impl, prev_impl)

      for key <- [
            :stub_embedding_profile,
            :stub_embedding_reject,
            :embedding_outage,
            :reembed_batch_size,
            :source_owner_notify
          ] do
        Application.delete_env(:retrieval_node, key)
      end

      Application.put_env(:retrieval_node, :source_owner_notify, false)
    end)

    :ok
  end

  defp switch_profile, do: Application.put_env(:retrieval_node, :stub_embedding_profile, @other)

  defp source(attrs \\ []) do
    n = System.unique_integer([:positive])

    source =
      %Source{source_type: :jira_project, name: "src-#{n}", identifier: "SRC#{n}"}
      |> struct!(attrs)
      |> Repo.insert!()

    on_exit(fn -> SourceOwner.stop(source.id) end)
    source
  end

  defp chunk(source, content, attrs \\ []) do
    n = System.unique_integer([:positive])

    %Chunk{
      source_id: source.id,
      source_type: source.source_type,
      chunk_key: "k#{n}",
      content_hash: "h#{n}",
      content: content,
      context_breadcrumb: "doc #{n}",
      metadata: %{"issue_key" => "I-#{n}"},
      embedding: Pgvector.new(StubImpl.embed("before"))
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  defp reload(chunk), do: Repo.get!(Chunk, chunk.id)
  defp mailbox, do: Repo.all(from p in PendingChunk, order_by: p.id)

  defp expected_vector(chunk),
    do: StubImpl.embed(EmbedText.legacy_text(chunk.context_breadcrumb, chunk.content))

  defp vector(chunk), do: chunk.embedding |> Pgvector.to_list()

  defp assert_reembedded(chunk) do
    fresh = reload(chunk)
    assert fresh.embedding_profile == @other
    assert_in_delta hd(vector(fresh)), hd(expected_vector(chunk)), 1.0e-6
    text = EmbedText.legacy_text(chunk.context_breadcrumb, chunk.content)

    assert fresh.metadata["embed_hash"] ==
             Base.encode16(:crypto.hash(:sha256, text), case: :lower)

    assert fresh.metadata["issue_key"] == chunk.metadata["issue_key"]
  end

  describe "profiles" do
    test "both real impls report the space unrecorded chunks are in" do
      assert NxServingImpl.profile() == Embedding.baseline_profile()
      assert LlamaCppSidecarImpl.profile() == Embedding.baseline_profile()
    end

    test "the in-process profile follows the configured model" do
      prev = Application.fetch_env!(:retrieval_node, RetrievalNode.Embedding.Serving)

      on_exit(fn ->
        Application.put_env(:retrieval_node, RetrievalNode.Embedding.Serving, prev)
      end)

      Application.put_env(
        :retrieval_node,
        RetrievalNode.Embedding.Serving,
        Keyword.put(prev, :model, "acme/other-model")
      )

      assert NxServingImpl.profile() == "bumblebee:acme/other-model:no-prefix:384"
      assert LlamaCppSidecarImpl.profile() == Embedding.baseline_profile()
    end

    test "a NULL profile means the baseline, so a deploy makes nothing stale" do
      source = source()
      unrecorded = chunk(source, "old", embedding_profile: nil)

      assert Reembed.stale_source_ids() == []
      assert Reembed.hand_over(source.id) == :ok
      assert mailbox() == []

      baseline = Chunk |> Chunk.embedded_with(Embedding.baseline_profile()) |> Repo.all()
      assert Enum.map(baseline, & &1.id) == [unrecorded.id]
    end

    test "after a switch, NULL, other-profile and unembedded chunks are stale" do
      unrecorded = source()
      chunk(unrecorded, "old", embedding_profile: nil)
      current = source()
      chunk(current, "new", embedding_profile: @other)
      unembedded = source()
      chunk(unembedded, "none", embedding: nil, embedding_profile: @other)
      switch_profile()

      assert Enum.sort(Reembed.stale_source_ids()) ==
               Enum.sort([unrecorded.id, unembedded.id])

      assert Reembed.stale_source_ids(unrecorded.name) == [unrecorded.id]
      assert Reembed.stale_source_ids(current.name) == []
    end
  end

  describe "ingest" do
    defp apply_file(source, content) do
      {:ok, _} =
        PendingChunks.insert_raw_all([
          %{
            source: "git",
            source_id: source.id,
            source_type: "git_repo",
            natural_key: "repo:#{source.id}:a.txt",
            content_hash: "h-#{System.unique_integer([:positive])}",
            raw_content: content,
            metadata: %{"path" => "a.txt"}
          }
        ])

      {:ok, stats} = SourceOwner.drain(source.id)
      stats
    end

    defp profiles, do: Repo.all(from c in Chunk, select: c.embedding_profile)

    test "reuses a vector only within its profile, and records it on every chunk" do
      source = source(source_type: :git_repo)

      assert apply_file(source, "one\n\ntwo\n").embedded == 2
      assert Enum.uniq(profiles()) == [Embedding.baseline_profile()]

      # Unrecorded rows are reusable in the baseline space, and get stamped.
      Repo.update_all(Chunk, set: [embedding_profile: nil])
      stats = apply_file(source, "one\n\ntwo\n\nthree\n")
      assert {stats.embedded, stats.reused} == {3, 2}
      assert Enum.uniq(profiles()) == [Embedding.baseline_profile()]

      switch_profile()
      stats = apply_file(source, "one\n\ntwo\n\nthree\n\nfour\n")
      # Cumulative since the owner started: 4 more embedded, none reused.
      assert {stats.embedded, stats.reused} == {7, 2}
      assert Enum.uniq(profiles()) == [@other]
    end
  end

  describe "in place, through the owner's mailbox" do
    test "re-embeds the stale chunks in batches and leaves the rest" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 2)
      source = source()
      stale = for n <- 1..5, do: chunk(source, "stale #{n}")
      current = chunk(source, "current", embedding_profile: @other)
      elsewhere = chunk(source(), "another source")
      switch_profile()

      assert Reembed.hand_over(source.id) == :ok
      assert [%{status: "reembed", source: "jira_project"}] = mailbox()

      assert {:ok, %{embedded: 5, failed: 0}} = SourceOwner.drain(source.id)

      Enum.each(stale, &assert_reembedded/1)
      assert reload(current).updated_at == current.updated_at
      assert vector(reload(current)) == vector(current)
      assert reload(elsewhere).embedding_profile == nil
      assert mailbox() == []
    end

    test "a notified owner works through every batch without waiting to idle out" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 1)
      Application.put_env(:retrieval_node, :source_owner_notify, true)
      source = source()
      # More batches than a row has attempts: each batch starts them over.
      stale = for n <- 1..7, do: chunk(source, "stale #{n}")
      switch_profile()

      assert Reembed.hand_over(source.id) == :ok
      [row] = mailbox()
      assert {:snooze, _} = perform_job(ReembedSync, %{"row_id" => row.id})
      wait_until(fn -> mailbox() == [] end)
      Enum.each(stale, &assert_reembedded/1)
    end

    test "notifies during a long drain queue only one continuation" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 1)
      Application.put_env(:retrieval_node, :source_owner_notify, true)
      source = source()
      SourceOwner.notify(source.id)
      owner = SourceOwner.whereis(source.id)
      :sys.suspend(owner)

      for n <- 1..30, do: chunk(source, "stale #{n}")
      switch_profile()
      PendingChunks.insert_reembed(source, @other)
      for _ <- 1..5, do: SourceOwner.notify(source.id)

      # The second suspend lands behind the five notifies.
      :sys.resume(owner)
      :sys.suspend(owner)
      {:messages, messages} = Process.info(owner, :messages)
      assert Enum.count(messages, &(&1 == :drain)) == 1

      :sys.resume(owner)
      SourceOwner.stop(source.id)
    end

    test "rejected chunks that fill a batch don't hold back the rest" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 1)
      source = source()
      bad = chunk(source, "poison", chunk_key: "a")
      good = chunk(source, "good", chunk_key: "b")
      switch_profile()
      Application.put_env(:retrieval_node, :stub_embedding_reject, "poison")
      Reembed.hand_over(source.id)
      [row] = mailbox()
      :ok = PendingChunks.mark_failure(row, :boom, DateTime.utc_now())

      assert {:ok, %{embedded: 0}} = Reembed.apply(row)
      assert [%{last_error: nil, retry_after: nil} = row] = mailbox()
      assert {:ok, %{embedded: 1}} = Reembed.apply(row)
      assert_reembedded(good)
      assert reload(bad).embedding_profile == nil
    end

    test "a git source that can't sync is done in place too" do
      for attrs <- [[active: false], [policy: :deny]] do
        source = source([source_type: :git_repo] ++ attrs)
        stale = chunk(source, "code", metadata: %{"path" => "a.ex"})
        switch_profile()

        assert Reembed.hand_over(source.id) == :ok
        assert {:ok, %{embedded: 1}} = SourceOwner.drain(source.id)
        assert reload(stale).embedding_profile == @other
      end

      refute_enqueued(worker: RepoSync)
    end

    test "the reembed row is separate from files' rows, and a repeat replaces it" do
      source = source()
      PendingChunks.insert_reembed(source, @other)
      newest = PendingChunks.insert_reembed(source, @other)

      {:ok, [file_row]} =
        PendingChunks.insert_raw_all([
          %{
            source: "jira",
            source_id: source.id,
            source_type: "jira_project",
            natural_key: "jira:I-1",
            content_hash: "h",
            raw_content: "text",
            metadata: %{"issue_key" => "I-1"}
          }
        ])

      assert PendingChunks.collapse_source(source.id) == 1
      assert Enum.map(mailbox(), & &1.id) == [newest.id, file_row]
      assert PendingChunks.pending_source_ids() == [source.id]
    end

    test "an embedding outage keeps the row and spends no attempt" do
      Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)
      source = source()
      stale = chunk(source, "stale")
      switch_profile()
      Reembed.hand_over(source.id)
      Application.put_env(:retrieval_node, :embedding_outage, true)

      assert {:ok, %{unavailable: true}} = SourceOwner.drain(source.id)
      assert [%{status: "reembed", attempts: 0}] = mailbox()
      assert reload(stale).embedding_profile == nil

      Application.put_env(:retrieval_node, :embedding_outage, false)
      assert {:ok, %{unavailable: false}} = SourceOwner.drain(source.id)
      assert_reembedded(stale)
      assert mailbox() == []
    end

    test "a rejected chunk stays stale without holding back the others" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 2)
      source = source()
      good = for n <- 1..4, do: chunk(source, "good #{n}")
      bad = chunk(source, "poison")
      switch_profile()
      Application.put_env(:retrieval_node, :stub_embedding_reject, "poison")
      Reembed.hand_over(source.id)

      assert {:ok, %{embedded: 4, failed: 0}} = SourceOwner.drain(source.id)
      Enum.each(good, &assert_reembedded/1)
      assert reload(bad).embedding_profile == nil
      assert mailbox() == []
    end

    test "a switch of profile partway through starts the batches over" do
      Application.put_env(:retrieval_node, :reembed_batch_size, 2)
      source = source()
      chunks = for n <- 1..3, do: chunk(source, "stale #{n}")
      switch_profile()
      Reembed.hand_over(source.id)

      # One batch under the first profile, leaving a cursor behind.
      [row] = mailbox()
      assert {:ok, %{embedded: 2}} = Reembed.apply(row)

      Application.put_env(:retrieval_node, :stub_embedding_profile, "test:third:384")
      assert {:ok, %{failed: 0}} = SourceOwner.drain(source.id)

      assert Enum.map(chunks, &reload(&1).embedding_profile) ==
               List.duplicate("test:third:384", 3)

      assert mailbox() == []
    end

    test "each reembed row has a wake-up job of its own" do
      source = source()
      chunk(source, "stale")
      switch_profile()

      assert Reembed.hand_over(source.id) == :ok
      assert [row] = mailbox()
      assert_enqueued(worker: ReembedSync, args: %{row_id: row.id})

      # A newer row replaces it and has a job of its own.
      assert Reembed.hand_over(source.id) == :ok
      [_, newer] = mailbox()
      assert_enqueued(worker: ReembedSync, args: %{row_id: newer.id})
      PendingChunks.collapse_source(source.id)
      assert perform_job(ReembedSync, %{"row_id" => row.id}) == :ok
    end

    test "the wake-up job repeats until the row is finished, however it was missed" do
      Application.put_env(:retrieval_node, :source_owner_notify, true)
      source = source(active: false)
      stale = chunk(source, "stale")
      switch_profile()
      row = PendingChunks.insert_reembed(source, @other)
      later = DateTime.add(DateTime.utc_now(), 3600)
      :ok = PendingChunks.mark_failure(row, :boom, later)

      # Backing off: nothing to drain yet, but the job stays.
      assert {:snooze, seconds} = perform_job(ReembedSync, %{"row_id" => row.id})
      assert seconds > 0
      SourceOwner.stop(source.id)
      assert [%{status: "reembed"}] = mailbox()

      # Due, with no owner running: the next wake-up starts one.
      Repo.update_all(PendingChunk, set: [retry_after: nil])
      assert {:snooze, _} = perform_job(ReembedSync, %{"row_id" => row.id})
      wait_until(fn -> mailbox() == [] end)
      assert_reembedded(stale)
      assert perform_job(ReembedSync, %{"row_id" => row.id}) == :ok
    end

    test "the wake-up job ends when the row is given up on" do
      source = source()
      row = PendingChunks.insert_reembed(source, @other)

      Repo.update_all(where(PendingChunk, id: ^row.id),
        set: [attempts: SourceOwner.max_file_attempts()]
      )

      # The last attempt is counted before it runs, so a live owner may still
      # be making it.
      SourceOwner.drain(source.id)
      assert {:snooze, _} = perform_job(ReembedSync, %{"row_id" => row.id})

      SourceOwner.stop(source.id)
      assert perform_job(ReembedSync, %{"row_id" => row.id}) == :ok
    end

    test "any other failure marks the row and keeps its place" do
      source = source()
      # FailingImpl reports the baseline, so this chunk is stale for it.
      stale = chunk(source, "stale", embedding_profile: @other)
      Application.put_env(:retrieval_node, :embedding_impl, RetrievalNode.Embedding.FailingImpl)
      assert Reembed.hand_over(source.id) == :ok

      assert {:ok, %{failed: 1}} = SourceOwner.drain(source.id)
      assert [%{status: "reembed", attempts: 1, retry_after: %DateTime{}} = row] = mailbox()
      assert row.last_error =~ "embedding exploded"
      assert vector(reload(stale)) == vector(stale)
    end
  end

  describe "a syncable git source" do
    test "gets a full RepoSync instead of a reembed row" do
      source = source(source_type: :git_repo)
      chunk(source, "code")
      switch_profile()

      assert Reembed.hand_over(source.id) == :ok
      assert_enqueued(worker: RepoSync, args: %{source_id: source.id, full: true})
      assert mailbox() == []
    end

    test "snoozes while a running sync blocks the full one" do
      source = source(source_type: :git_repo)
      chunk(source, "code")
      switch_profile()

      {:ok, job} = Oban.insert(RepoSync.new(%{"source_id" => source.id}))
      Repo.update_all(where(Oban.Job, id: ^job.id), set: [state: "executing"])

      assert {:snooze, seconds} = Reembed.hand_over(source.id)
      assert seconds > 0
    end

    for {option, worker} <- [
          {"pull_requests", PullRequestSync},
          {"issues", IssueSync},
          {"releases", ReleaseSync}
        ] do
      test "gets its #{option} re-chunked too, once neither sync is running" do
        source = source(source_type: :git_repo, config: %{unquote(option) => true})
        chunk(source, "text")
        switch_profile()

        {:ok, job} = Oban.insert(unquote(worker).new(%{"source_id" => source.id}))
        Repo.update_all(where(Oban.Job, id: ^job.id), set: [state: "executing"])
        assert {:snooze, _} = Reembed.hand_over(source.id)
        # Not the files' alone: the next try would queue them again.
        refute_enqueued(worker: RepoSync)

        Repo.delete!(job)
        assert Reembed.hand_over(source.id) == :ok
        assert_enqueued(worker: RepoSync, args: %{source_id: source.id, full: true})
        assert_enqueued(worker: unquote(worker), args: %{source_id: source.id, rechunk: true})
      end
    end
  end

  describe "requesting" do
    test "queues one job per source with stale chunks" do
      stale = source()
      chunk(stale, "stale")
      also_stale = source()
      chunk(also_stale, "stale too")
      current = source()
      chunk(current, "current", embedding_profile: @other)
      switch_profile()

      assert Reembed.request() == {:ok, :queued}
      assert Reembed.request() == {:ok, :already_queued}
      assert_enqueued(worker: ReembedSync, args: %{source_name: nil})

      assert :ok = perform_job(ReembedSync, %{"source_name" => nil})
      assert_enqueued(worker: ReembedSync, args: %{source_id: stale.id})
      assert_enqueued(worker: ReembedSync, args: %{source_id: also_stale.id})
      refute_enqueued(worker: ReembedSync, args: %{source_id: current.id})

      assert :ok = perform_job(ReembedSync, %{"source_id" => stale.id})
      assert [%{status: "reembed"}] = mailbox()
    end

    test "can name one source, and rejects a name no source has" do
      source = source()

      assert Reembed.request("nope") == {:error, :unknown_source}
      assert_raise ArgumentError, ~r/"nope"/, fn -> Reembed.request!("nope") end
      assert Reembed.request!(source.name) =~ "Queued"
      assert_enqueued(worker: ReembedSync, args: %{source_name: source.name})
    end

    test "a source deleted since it was queued is a no-op" do
      assert Reembed.hand_over(Ecto.UUID.generate()) == :ok
    end

    test "the status report counts unrecorded chunks under the baseline" do
      source = source()
      chunk(source, "a", embedding_profile: nil)
      chunk(source, "b", embedding_profile: Embedding.baseline_profile())
      PendingChunks.insert_reembed(source, @other)

      report = Reembed.status_report()
      assert report =~ "#{Embedding.baseline_profile()}: 2"
      assert report =~ "reembed: 1"
    end

    test "the mix task refuses arguments it doesn't know" do
      assert ReembedTask.parse_args([]) == {:ok, []}
      assert ReembedTask.parse_args(["--source", "a"]) == {:ok, [source: "a"]}
      assert ReembedTask.parse_args(["--status"]) == {:ok, [status: true]}
      assert ReembedTask.parse_args(["--al"]) == :error
      assert ReembedTask.parse_args(["naboo"]) == :error
    end
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
