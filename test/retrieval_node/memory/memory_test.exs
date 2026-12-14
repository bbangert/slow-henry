defmodule RetrievalNode.MemoryTest do
  use RetrievalNode.DataCase, async: true

  alias RetrievalNode.Memory
  alias RetrievalNode.Memory.{Caller, Device, Entry, Query}

  @secret "AKIA1234567890ABCDEF"

  defp caller(board \\ "board-a", task \\ "task-1") do
    {:ok, c} = Caller.new(board, task)
    c
  end

  defp remember!(c, text, extra \\ %{}) do
    {:ok, %{id: id}} = Memory.remember(c, Map.merge(%{"kind" => "fact", "text" => text}, extra))
    id
  end

  defp recall_ids(query, extra \\ %{}) do
    {:ok, rows} = Memory.recall(Map.merge(%{"query" => query}, extra))
    Enum.map(rows, & &1.id)
  end

  describe "fuse/2" do
    test "sums reciprocal ranks and breaks ties toward the higher id" do
      assert [{3, s3}, {1, s1}, {2, s2}] = Query.fuse([[3, 1], [2, 1, 3]], 10)
      assert_in_delta s3, 1 / 61 + 1 / 63, 1.0e-12
      assert_in_delta s1, 1 / 62 + 1 / 62, 1.0e-12
      assert_in_delta s2, 1 / 61, 1.0e-12
      assert [{9, _}, {5, _}] = Query.fuse([[5], [9]], 10)
      assert [{3, _}] = Query.fuse([[3, 1], [2, 1, 3]], 1)
    end
  end

  describe "remember/2 and recall/1" do
    test "stores fields attributed to the caller" do
      c = caller()

      assert {:ok, %{id: id, created_at: %DateTime{}, embedded: false}} =
               Memory.remember(c, %{
                 "kind" => "fact",
                 "scope" => "dev1",
                 "text" => "the sensor warms up",
                 "refs" => [1, "x"]
               })

      assert %Entry{
               kind: "fact",
               scope: "dev1",
               refs: [1, "x"],
               board: "board-a",
               source_task: "task-1"
             } =
               Repo.get!(Entry, id)
    end

    test "rejects invalid input and the reserved kind" do
      c = caller()

      assert {:error, :reserved_kind} =
               Memory.remember(c, %{"kind" => "tombstone", "text" => "x"})

      assert {:error, {:invalid_argument, "text"}} = Memory.remember(c, %{"kind" => "fact"})

      assert {:error, :too_large} =
               Memory.remember(c, %{"kind" => "fact", "text" => String.duplicate("a", 65_537)})
    end

    test "ranks by keyword relevance, ties to the higher id, and returns row maps" do
      c = caller("board-a", nil)
      a = remember!(c, "banana banana banana")
      b = remember!(c, "banana")
      c2 = remember!(c, "banana")
      _other = remember!(c, "cherry")

      assert [^a, ^c2, ^b] = recall_ids("banana")

      assert {:ok, [row | _]} = Memory.recall(%{"query" => "banana"})

      assert %{
               id: ^a,
               kind: "fact",
               scope: nil,
               text: _,
               created_at: %DateTime{},
               source_task: nil,
               board: "board-a",
               score: score
             } = row

      assert is_float(score)
    end

    test "scope filter is exact" do
      c = caller()
      a = remember!(c, "pump alarm", %{"scope" => "x"})
      _b = remember!(c, "pump alarm", %{"scope" => "y"})
      _c = remember!(c, "pump alarm")
      assert [^a] = recall_ids("pump", %{"scope" => "x"})
    end

    test "k defaults to 8 and caps results" do
      c = caller()
      for i <- 1..12, do: remember!(c, "widget #{i}")
      assert length(recall_ids("widget")) == 8
      assert length(recall_ids("widget", %{"k" => 3})) == 3
      assert length(recall_ids("widget", %{"k" => 100})) == 12
      assert {:error, :invalid} = Memory.recall(%{"query" => "widget", "k" => 101})
      assert {:error, :invalid} = Memory.recall(%{"query" => " "})
    end

    test "other boards' memories are readable" do
      id = remember!(caller("board-b"), "shared lesson")
      assert [^id] = recall_ids("lesson")
    end

    test "superseded and tombstone rows are not returned" do
      c = caller()
      id = remember!(c, "obsolete gizmo")

      {:ok, %{tombstone: t}} =
        Memory.forget(c, %{"id" => id, "reason" => "obsolete gizmo reason"})

      assert recall_ids("gizmo") == []
      refute t in recall_ids("obsolete")
    end
  end

  describe "journal/2" do
    test "creates, reuses, finishes, and scopes tasks per board" do
      c = caller("board-a", "worker")

      assert {:ok, %{id: _, task_id: t1, at: %DateTime{}}} =
               Memory.journal(c, %{"task" => "job", "entry" => "one"})

      assert {:ok, %{task_id: ^t1}} = Memory.journal(c, %{"task" => "job", "entry" => "two"})
      assert %{finished_at: nil} = Repo.get!(RetrievalNode.Memory.MemoryTask, t1)

      assert {:ok, %{task_id: ^t1, id: jid}} =
               Memory.journal(c, %{"task" => "job", "entry" => "three", "summary" => "done"})

      assert %{summary: "done", finished_at: %DateTime{}} =
               Repo.get!(RetrievalNode.Memory.MemoryTask, t1)

      assert %{source_task: "worker", entry: "three"} =
               Repo.get!(RetrievalNode.Memory.JournalEntry, jid)

      assert {:ok, %{task_id: t2}} =
               Memory.journal(caller("board-b", nil), %{"task" => "job", "entry" => "x"})

      assert t2 != t1
    end

    test "validates arguments" do
      assert {:error, {:invalid_argument, "task"}} = Memory.journal(caller(), %{"entry" => "x"})
      assert {:error, {:invalid_argument, "entry"}} = Memory.journal(caller(), %{"task" => "t"})
    end
  end

  describe "device_note/2" do
    test "creates, appends with a newline, and separates boards" do
      a = caller("board-a")

      assert {:ok, %{id: "dev", updated_at: %DateTime{}}} =
               Memory.device_note(a, %{"device_id" => "dev", "text" => "one"})

      assert {:ok, _} = Memory.device_note(a, %{"device_id" => "dev", "text" => "two"})

      assert {:ok, _} =
               Memory.device_note(caller("board-b"), %{"device_id" => "dev", "text" => "other"})

      notes = fn board ->
        Repo.get_by!(RetrievalNode.Memory.Device, board: board, id: "dev").notes
      end

      assert notes.("board-a") == "one\ntwo"
      assert notes.("board-b") == "other"
    end

    test "refuses past 65,536 bytes without writing" do
      c = caller()
      big = String.duplicate("a", 65_530)
      assert {:ok, _} = Memory.device_note(c, %{"device_id" => "d", "text" => big})

      assert {:error, :too_large} =
               Memory.device_note(c, %{"device_id" => "d", "text" => "1234567"})

      assert {:ok, _} = Memory.device_note(c, %{"device_id" => "d", "text" => "12345"})
      assert {:error, :too_large} = Memory.device_note(c, %{"device_id" => "d", "text" => "x"})

      assert Repo.get_by!(RetrievalNode.Memory.Device, board: "board-a", id: "d").notes ==
               big <> "\n12345"
    end
  end

  describe "capture_register/2" do
    test "links a task only when the caller has one" do
      assert {:ok, %{id: id1, created_at: %DateTime{}}} =
               Memory.capture_register(caller("board-a", nil), %{"path" => "/a.log"})

      assert %{task_id: nil, meta: %{}, board: "board-a"} =
               Repo.get!(RetrievalNode.Memory.Capture, id1)

      assert {:ok, %{id: id2}} =
               Memory.capture_register(caller("board-a", "tk"), %{
                 "path" => "/b.log",
                 "meta" => %{"n" => 1}
               })

      assert {:ok, %{id: id3}} =
               Memory.capture_register(caller("board-a", "tk"), %{"path" => "/c.log"})

      c2 = Repo.get!(RetrievalNode.Memory.Capture, id2)
      assert c2.task_id && c2.meta == %{"n" => 1}
      assert Repo.get!(RetrievalNode.Memory.Capture, id3).task_id == c2.task_id
    end
  end

  describe "forget/2" do
    test "writes a tombstone and supersedes the target" do
      c = caller()
      id = remember!(c, "wrong fact", %{"scope" => "s"})

      assert {:ok, %{id: ^id, tombstone: t, superseded_by: t}} =
               Memory.forget(c, %{"id" => id, "reason" => "it was wrong"})

      assert %Entry{
               kind: "tombstone",
               scope: "s",
               text: "it was wrong",
               refs: [^id],
               board: "board-a",
               source_task: "task-1"
             } = Repo.get!(Entry, t)

      assert Repo.get!(Entry, id).superseded_by == t
    end

    test "replaced_by points the target at the replacement" do
      c = caller()
      old = remember!(c, "old")
      new = remember!(caller("board-b"), "new")

      assert {:ok, %{superseded_by: ^new}} =
               Memory.forget(c, %{"id" => old, "reason" => "r", "replaced_by" => new})

      assert Repo.get!(Entry, old).superseded_by == new
    end

    test "ids beyond bigint are invalid" do
      big = 9_223_372_036_854_775_808
      assert {:error, :invalid} = Memory.forget(caller(), %{"id" => big, "reason" => "r"})

      assert {:error, :invalid} =
               Memory.forget(caller(), %{"id" => 1, "replaced_by" => big, "reason" => "r"})
    end

    test "not_found cases" do
      c = caller()
      live = remember!(c, "live")
      gone = remember!(c, "gone")
      {:ok, %{tombstone: tomb}} = Memory.forget(c, %{"id" => gone, "reason" => "r"})
      other = remember!(caller("board-b"), "theirs")

      for args <- [
            %{"id" => 999_999},
            %{"id" => gone},
            %{"id" => tomb},
            %{"id" => live, "replaced_by" => gone},
            %{"id" => live, "replaced_by" => tomb},
            %{"id" => live, "replaced_by" => 999_999},
            %{"id" => other}
          ] do
        assert {:error, :not_found} = Memory.forget(c, Map.put(args, "reason", "r")),
               inspect(args)
      end

      assert Repo.get!(Entry, other).superseded_by == nil
      assert Repo.get!(Entry, live).superseded_by == nil
      assert Repo.aggregate(from(e in Entry, where: e.kind == "tombstone"), :count) == 1
    end
  end

  describe "scrubbing" do
    test "secrets are stored redacted and recall returns the redacted text" do
      c = caller()
      secret = "AKIA1234567890ABCDEF"
      id = remember!(c, "deploy key #{secret} for rig")
      stored = Repo.get!(Entry, id).text
      refute stored =~ secret
      assert stored =~ "[REDACTED:"
      assert {:ok, [%{text: ^stored}]} = Memory.recall(%{"query" => "deploy"})
    end

    test "other free-text writes are scrubbed too" do
      c = caller()
      secret = "AKIA1234567890ABCDEF"

      assert {:ok, %{id: jid}} =
               Memory.journal(c, %{"task" => "t", "entry" => secret, "summary" => secret})

      j = Repo.get!(RetrievalNode.Memory.JournalEntry, jid)
      refute j.entry =~ secret
      assert {:ok, _} = Memory.device_note(c, %{"device_id" => "d", "text" => secret})
      refute Repo.get_by!(RetrievalNode.Memory.Device, board: "board-a", id: "d").notes =~ secret
    end

    test "nested refs and meta strings are redacted; secret keys and names are rejected" do
      c = caller()
      id = remember!(c, "x", %{"refs" => [%{"k" => ["see #{@secret}"]}]})
      refute inspect(Repo.get!(Entry, id).refs) =~ @secret
      assert inspect(Repo.get!(Entry, id).refs) =~ "[REDACTED:"

      assert {:ok, %{id: cid}} =
               Memory.capture_register(c, %{
                 "path" => "/a",
                 "meta" => %{"a" => %{"b" => [@secret]}}
               })

      refute inspect(Repo.get!(RetrievalNode.Memory.Capture, cid).meta) =~ @secret

      assert {:error, :secret_rejected} =
               Memory.capture_register(c, %{"path" => "/a", "meta" => %{@secret => 1}})

      assert {:error, :secret_rejected} =
               Memory.remember(c, %{"kind" => "fact", "text" => "x", "refs" => [%{@secret => 1}]})

      assert {:error, :secret_rejected} = Memory.capture_register(c, %{"path" => "/#{@secret}"})

      for {op, args} <- [
            {&Memory.remember/2, %{"kind" => @secret, "text" => "x"}},
            {&Memory.remember/2, %{"kind" => "fact", "scope" => @secret, "text" => "x"}},
            {&Memory.journal/2, %{"task" => @secret, "entry" => "x"}},
            {&Memory.device_note/2, %{"device_id" => @secret, "text" => "x"}}
          ] do
        assert {:error, :secret_rejected} = op.(c, args), inspect(args)
      end

      assert {:error, :secret_rejected} = Caller.new(@secret, nil)
      assert {:error, :secret_rejected} = Caller.new("b", @secret)
    end

    test "text that grows past the cap when redacted is too_large" do
      c = caller()
      text = String.duplicate("a", 65_536 - 21) <> " " <> @secret
      assert byte_size(text) == 65_536

      assert {:error, :too_large} = Memory.remember(c, %{"kind" => "fact", "text" => text})
      assert {:error, :too_large} = Memory.device_note(c, %{"device_id" => "new", "text" => text})
      assert Repo.get_by(Device, board: "board-a", id: "new") == nil
    end

    test "a private key split across two device notes is not stored in plaintext" do
      c = caller()
      begin = "-----BEGIN RSA PRIVATE KEY-----"
      rest = "keybodypayload\n-----END RSA PRIVATE KEY-----"
      assert {:ok, _} = Memory.device_note(c, %{"device_id" => "k", "text" => begin})
      Memory.device_note(c, %{"device_id" => "k", "text" => rest})
      notes = Repo.get_by!(Device, board: "board-a", id: "k").notes
      refute notes =~ "keybodypayload"
      refute notes =~ "END RSA PRIVATE KEY"
    end
  end
end
