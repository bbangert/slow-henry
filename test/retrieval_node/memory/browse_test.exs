defmodule RetrievalNode.Memory.BrowseTest do
  use RetrievalNode.DataCase, async: true

  import Ecto.Query

  alias RetrievalNode.Memory.{Browse, Entry}
  alias RetrievalNode.Repo

  defp insert!(attrs) do
    Repo.insert!(
      struct!(Entry, Map.merge(%{kind: "fact", text: "text", board: "board-aaaa"}, attrs))
    )
  end

  defp ids(params) do
    {rows, _next} = params |> Browse.normalize() |> Browse.list()
    Enum.map(rows, & &1.id)
  end

  describe "normalize/1" do
    test "drops unknown keys, caps q, ignores a bad cursor and NUL bytes" do
      f = Browse.normalize(%{"q" => String.duplicate("a", 500), "evil" => "x", "cursor" => "abc"})
      assert String.length(f.q) == 200
      assert f.cursor == nil
      assert Browse.normalize(%{"q" => "a\0b"}).q == "ab"
      assert Browse.normalize(%{"cursor" => "-3"}).cursor == nil
      assert Browse.normalize(%{"cursor" => "99999999999999999999"}).cursor == nil
      assert Browse.normalize(%{"cursor" => "7"}).cursor == 7

      assert Browse.normalize(%{"q" => ["x"], "board" => %{}}) |> Map.take([:q, :board]) ==
               %{q: "", board: ""}
    end
  end

  describe "list/1" do
    test "newest first, with an embedded flag and no vector" do
      a = insert!(%{text: "one"})
      b = insert!(%{text: "two"})

      Repo.update_all(from(e in Entry, where: e.id == ^a.id),
        set: [embedding: Pgvector.new(List.duplicate(0.1, 384))]
      )

      {rows, nil} = Browse.list(Browse.normalize(%{}))
      assert Enum.map(rows, & &1.id) == [b.id, a.id]
      assert [%{embedded: false}, %{embedded: true}] = rows
      refute Map.has_key?(hd(rows), :embedding)
    end

    test "includes superseded rows and tombstones unless hidden" do
      live = insert!(%{})
      old = insert!(%{superseded_by: live.id})
      tomb = insert!(%{kind: "tombstone", refs: [old.id]})
      assert ids(%{}) == [tomb.id, old.id, live.id]
      assert ids(%{"hide" => "true"}) == [live.id]
    end

    test "filters by q, board and scope, alone and combined" do
      a = insert!(%{text: "postgres tuning", board: "b1", scope: "db"})
      b = insert!(%{text: "postgres backups", board: "b2", scope: "ops"})
      c = insert!(%{text: "cooking pasta", board: "b1", scope: "ops"})
      assert ids(%{"q" => "postgres"}) == [b.id, a.id]
      assert ids(%{"board" => "b1"}) == [c.id, a.id]
      assert ids(%{"scope" => "ops"}) == [c.id, b.id]
      assert ids(%{"q" => "postgres", "board" => "b2", "scope" => "ops"}) == [b.id]
      assert ids(%{"board" => "nope"}) == []
    end

    test "tsquery-hostile q does not raise" do
      insert!(%{text: "hello"})

      for q <- ["&|!()", "'", "\"unbalanced", "a & | b", "<->", ":*", "\\"] do
        assert is_list(ids(%{"q" => q}))
      end
    end

    test "pages by cursor without duplicates" do
      for i <- 1..(Browse.page_size() + 5), do: insert!(%{text: "m#{i}"})
      {first, next} = Browse.list(Browse.normalize(%{}))
      assert length(first) == Browse.page_size()
      assert is_integer(next)
      {second, nil} = Browse.list(%{Browse.normalize(%{}) | cursor: next})
      assert length(second) == 5
      all = Enum.map(first ++ second, & &1.id)
      assert all == Enum.sort(all, :desc)
      assert all == Enum.uniq(all)
    end
  end

  test "boards/0 and scopes/0 are distinct and sorted; null scopes excluded" do
    insert!(%{board: "b2", scope: "z"})
    insert!(%{board: "b1", scope: "a"})
    insert!(%{board: "b1", scope: nil})
    insert!(%{board: "b1", scope: "a"})
    assert Browse.boards() == ["b1", "b2"]
    assert Browse.scopes() == ["a", "z"]
  end
end
