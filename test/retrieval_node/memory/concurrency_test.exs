defmodule RetrievalNode.Memory.ConcurrencyTest do
  # Each racing task runs on its own real connection (not the sandbox's single
  # shared one), so fixtures are committed and cleaned up by board name.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias RetrievalNode.Memory
  alias RetrievalNode.Memory.{Caller, Device, Entry}
  alias RetrievalNode.Repo

  setup do
    board = "conc-#{System.unique_integer([:positive])}"
    {:ok, caller} = Caller.new(board, nil)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!(
          """
          DELETE FROM oban_jobs WHERE queue = 'memory_embed'
          AND (args->>'id')::bigint IN (SELECT id FROM memories WHERE board = $1)
          """,
          [board]
        )

        Repo.query!("DELETE FROM memories WHERE board = $1", [board])
        Repo.query!("DELETE FROM memory_devices WHERE board = $1", [board])
      end)
    end)

    %{caller: caller, board: board}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp race(inputs, fun) do
    inputs
    |> Task.async_stream(fn input -> unboxed(fn -> fun.(input) end) end,
      max_concurrency: Enum.count(inputs),
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp remember!(caller, text) do
    {:ok, %{id: id}} =
      unboxed(fn -> Memory.remember(caller, %{"kind" => "fact", "text" => text}) end)

    id
  end

  test "concurrent forgets of one id: exactly one succeeds", %{caller: c, board: board} do
    for _ <- 1..20 do
      id = remember!(c, "contested")
      results = race(1..6, fn _ -> Memory.forget(c, %{"id" => id, "reason" => "r"}) end)
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :not_found})) == 5
    end

    tombstones =
      unboxed(fn ->
        Repo.aggregate(
          from(e in Entry, where: e.board == ^board and e.kind == "tombstone"),
          :count
        )
      end)

    assert tombstones == 20
  end

  test "forget A->B racing B->A never forms a cycle", %{caller: c} do
    for _ <- 1..30 do
      a = remember!(c, "a")
      b = remember!(c, "b")

      results =
        race([{a, b}, {b, a}], fn {id, other} ->
          Memory.forget(c, %{"id" => id, "replaced_by" => other, "reason" => "r"})
        end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :not_found})) == 1

      [sa, sb] =
        unboxed(fn ->
          Repo.all(
            from e in Entry, where: e.id in ^[a, b], order_by: e.id, select: e.superseded_by
          )
        end)

      refute sa == b and sb == a
    end
  end

  test "concurrent device notes keep every note and respect the cap", %{caller: c, board: board} do
    texts = for i <- 1..10, do: "note-#{i}"
    results = race(texts, &Memory.device_note(c, %{"device_id" => "dev", "text" => &1}))
    assert Enum.all?(results, &match?({:ok, _}, &1))

    notes = unboxed(fn -> Repo.get_by!(Device, board: board, id: "dev").notes end)
    assert notes |> String.split("\n") |> Enum.sort() == Enum.sort(texts)

    # Leave room for exactly one more 8-byte note, then race ten of them.
    filler = String.duplicate("a", 65_536 - 9 - byte_size(notes) - 1)

    assert {:ok, _} =
             unboxed(fn -> Memory.device_note(c, %{"device_id" => "dev", "text" => filler}) end)

    results =
      race(1..10, fn _ -> Memory.device_note(c, %{"device_id" => "dev", "text" => "12345678"}) end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :too_large})) == 9
    notes = unboxed(fn -> Repo.get_by!(Device, board: board, id: "dev").notes end)
    assert byte_size(notes) == 65_536
  end
end
