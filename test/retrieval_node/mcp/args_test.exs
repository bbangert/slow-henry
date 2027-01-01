defmodule RetrievalNode.MCP.ArgsTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.MCP.Args

  test "the limit is 256 bytes, not characters" do
    assert Args.text(:id, String.duplicate("a", 256)) == :ok
    assert {:error, "id too long" <> _} = Args.text(:id, String.duplicate("a", 257))
    assert {:error, "id too long" <> _} = Args.text(:id, String.duplicate("é", 129))
  end

  test "only an optional argument may be left out" do
    assert Args.optional_text(:repo, nil) == :ok
    assert {:error, "repo must not be blank"} = Args.optional_text(:repo, " ")
    assert {:error, "id must be a string"} = Args.text(:id, nil)
  end
end
