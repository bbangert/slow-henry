defmodule RetrievalNode.Memory.LimitsTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Memory.{Caller, Limits}

  defp name(v), do: Limits.name(%{"n" => v}, "n", :required)

  describe "name/3" do
    test "accepts and returns valid names" do
      assert {:ok, "abc"} = name("abc")
      assert {:ok, nil} = Limits.name(%{}, "n", :optional)
      assert {:ok, nil} = Limits.name(%{"n" => nil}, "n", :optional)
    end

    test "table of failures" do
      for {value, expected} <- [
            {nil, {:invalid_argument, "n"}},
            {5, {:invalid_argument, "n"}},
            {"", :invalid},
            {"a\0b", :invalid},
            {<<255, 254>>, :invalid},
            {String.duplicate("a", 257), :too_large}
          ] do
        assert {:error, ^expected} = name(value), inspect(value)
      end
    end

    test "256 characters and 1,024 bytes are separate limits" do
      assert {:ok, _} = name(String.duplicate("a", 256))
      assert {:ok, _} = name(String.duplicate("😀", 256))
      # 256 four-byte characters is exactly 1,024 bytes; one more character is too long.
      assert {:error, :too_large} = name(String.duplicate("😀", 257))
      assert {:error, :too_large} = name(String.duplicate("é", 257))
    end
  end

  describe "kind/1" do
    test "reserves tombstone" do
      assert {:error, :reserved_kind} = Limits.kind(%{"kind" => "tombstone"})
      assert {:ok, "fact"} = Limits.kind(%{"kind" => "fact"})
      assert {:error, {:invalid_argument, "kind"}} = Limits.kind(%{})
    end
  end

  describe "text/3" do
    test "rules" do
      t = fn v -> Limits.text(%{"t" => v}, "t", :required) end
      assert {:ok, ""} = t.("")
      assert {:ok, _} = t.(String.duplicate("a", 65_536))
      assert {:error, :too_large} = t.(String.duplicate("a", 65_537))
      assert {:error, :too_large} = t.(String.duplicate("é", 32_769))
      assert {:error, :invalid} = t.("a\0")
      assert {:error, :invalid} = t.(<<0xC3, 0x28>>)
      assert {:error, {:invalid_argument, "t"}} = t.(1)
      assert {:error, {:invalid_argument, "t"}} = Limits.text(%{}, "t", :required)
      assert {:ok, nil} = Limits.text(%{}, "t", :optional)
    end

    test "blank query is invalid" do
      assert {:error, :invalid} = Limits.query(%{"query" => "  \n"})
      assert {:error, {:invalid_argument, "query"}} = Limits.query(%{})
      assert {:ok, "x"} = Limits.query(%{"query" => "x"})
    end
  end

  describe "refs/1" do
    test "rules" do
      assert {:ok, []} = Limits.refs(%{})
      assert {:ok, [1, "a", %{"b" => nil}]} = Limits.refs(%{"refs" => [1, "a", %{"b" => nil}]})
      assert {:ok, _} = Limits.refs(%{"refs" => List.duplicate(1, 64)})
      assert {:error, :too_large} = Limits.refs(%{"refs" => List.duplicate(1, 65)})
      assert {:error, :too_large} = Limits.refs(%{"refs" => [String.duplicate("a", 65_536)]})
      assert {:error, :invalid} = Limits.refs(%{"refs" => [<<255>>]})
      assert {:error, {:invalid_argument, "refs"}} = Limits.refs(%{"refs" => "x"})
      # jsonb cannot hold a NUL in any string, however deeply nested.
      assert {:error, :invalid} = Limits.refs(%{"refs" => ["a\0b"]})
      assert {:error, :invalid} = Limits.refs(%{"refs" => [%{"k" => ["x", "y\0"]}]})
      assert {:error, :invalid} = Limits.meta(%{"meta" => %{"k\0" => 1}})
      assert {:ok, ["\\u0000"]} = Limits.refs(%{"refs" => ["\\u0000"]})
    end
  end

  describe "path/1 and meta/1" do
    test "path" do
      assert {:ok, "/a"} = Limits.path(%{"path" => "/a"})
      assert {:ok, _} = Limits.path(%{"path" => String.duplicate("a", 4096)})
      assert {:error, :too_large} = Limits.path(%{"path" => String.duplicate("a", 4097)})
      assert {:error, :invalid} = Limits.path(%{"path" => ""})
      assert {:error, {:invalid_argument, "path"}} = Limits.path(%{})
    end

    test "meta" do
      assert {:ok, %{}} = Limits.meta(%{})
      assert {:ok, %{"a" => 1}} = Limits.meta(%{"meta" => %{"a" => 1}})

      assert {:error, :too_large} =
               Limits.meta(%{"meta" => %{"a" => String.duplicate("a", 65_536)}})

      assert {:error, {:invalid_argument, "meta"}} = Limits.meta(%{"meta" => [1]})
    end
  end

  describe "k/1" do
    test "bounds" do
      assert {:ok, 8} = Limits.k(%{})
      assert {:ok, 1} = Limits.k(%{"k" => 1})
      assert {:ok, 100} = Limits.k(%{"k" => 100})
      assert {:error, :invalid} = Limits.k(%{"k" => 0})
      assert {:error, :invalid} = Limits.k(%{"k" => 101})
      assert {:error, {:invalid_argument, "k"}} = Limits.k(%{"k" => "3"})
    end
  end

  describe "forget_ids/1" do
    test "rules" do
      assert {:ok, 3, nil} = Limits.forget_ids(%{"id" => 3})
      assert {:ok, 3, 4} = Limits.forget_ids(%{"id" => 3, "replaced_by" => 4})

      assert {:ok, 9_223_372_036_854_775_807, nil} =
               Limits.forget_ids(%{"id" => 9_223_372_036_854_775_807})

      assert {:error, :invalid} = Limits.forget_ids(%{"id" => 9_223_372_036_854_775_808})

      assert {:error, :invalid} =
               Limits.forget_ids(%{"id" => 1, "replaced_by" => 9_223_372_036_854_775_808})

      assert {:error, :invalid} = Limits.forget_ids(%{"id" => 0})
      assert {:error, :invalid} = Limits.forget_ids(%{"id" => 3, "replaced_by" => 0})
      assert {:error, :invalid} = Limits.forget_ids(%{"id" => 3, "replaced_by" => 3})
      assert {:error, {:invalid_argument, "id"}} = Limits.forget_ids(%{"id" => "3"})
      assert {:error, {:invalid_argument, "id"}} = Limits.forget_ids(%{})

      assert {:error, {:invalid_argument, "replaced_by"}} =
               Limits.forget_ids(%{"id" => 1, "replaced_by" => "2"})
    end
  end

  describe "Caller.new/2" do
    test "validates board and task" do
      assert {:ok, %Caller{board: "b", task: nil}} = Caller.new("b", nil)
      assert {:ok, %Caller{task: "t"}} = Caller.new("b", "t")
      assert {:error, {:invalid_argument, "board"}} = Caller.new(nil, "t")
      assert {:error, :invalid} = Caller.new("", nil)
      assert {:error, :too_large} = Caller.new("b", String.duplicate("a", 257))
    end
  end
end
