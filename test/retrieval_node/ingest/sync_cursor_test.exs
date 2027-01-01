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
end
