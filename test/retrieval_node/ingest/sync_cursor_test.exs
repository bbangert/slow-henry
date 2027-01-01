defmodule RetrievalNode.Ingest.SyncCursorTest do
  use RetrievalNode.DataCase, async: true

  alias RetrievalNode.Ingest.SyncCursor
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source

  test "a worker's write keeps what the others saved, whatever it read before" do
    %{id: id} = Repo.insert!(%Source{source_type: :git_repo, name: "a", identifier: "a"})
    assert SyncCursor.get(id, "x") == nil

    # The first write creates the row, and a concurrent creation is no conflict.
    :ok = SyncCursor.put!(id, %{"x" => 1})
    state = SyncCursor.state!(id)
    assert state.cursor == %{"x" => 1}

    :ok = SyncCursor.put!(id, %{"y" => %{"a" => 1, "b" => 2}})
    :ok = SyncCursor.put!(id, %{"y" => %{"a" => 3}})
    :ok = SyncCursor.put!(id, %{"z" => nil})
    assert SyncCursor.state!(id).cursor == %{"x" => 1, "y" => %{"a" => 3}, "z" => nil}
    assert SyncCursor.get(id, "y") == %{"a" => 3}

    :ok = SyncCursor.delete!(id, "y")
    assert SyncCursor.state!(id).cursor == %{"x" => 1, "z" => nil}
    assert SyncCursor.state!(id).id == state.id
  end

  # A test can't overlap two writes in the sandbox's one transaction. What makes them
  # safe is that each is one statement: nothing is read first that could be stale.
  test "a write is a single statement that merges in the database" do
    %{id: id} = Repo.insert!(%Source{source_type: :git_repo, name: "a", identifier: "a"})
    test = self()
    # Runs in the process that queries.
    count = fn _, _, %{query: sql}, _ -> if self() == test, do: send(test, {:sql, sql}) end
    :telemetry.attach(id, [:retrieval_node, :repo, :query], count, nil)
    on_exit(fn -> :telemetry.detach(id) end)

    :ok = SyncCursor.put!(id, %{"x" => 1})
    assert_received {:sql, "INSERT INTO" <> sql}
    assert sql =~ "|| EXCLUDED.cursor"
    :ok = SyncCursor.delete!(id, "x")
    assert_received {:sql, "UPDATE" <> _}
    refute_received {:sql, _}
  end
end
