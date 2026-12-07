defmodule RetrievalNode.Chunking.GrammarPackTest do
  use ExUnit.Case, async: true

  # Calls the real NIF against the grammar cache; excluded by default (see
  # test_helper.exs). CI prefetches and runs it; locally run
  # `mix test --include tree_sitter`.
  @moduletag :tree_sitter

  alias RetrievalNode.Chunking.{GrammarPack, Grammars}

  test "cache_dir/0 returns the effective cache directory" do
    assert {:ok, dir} = GrammarPack.cache_dir()
    assert is_binary(dir) and dir != ""
  end

  test "downloaded_languages/0 sees the prefetched required grammars" do
    assert Grammars.required() -- GrammarPack.downloaded_languages() == []
  end

  test "download/1 normalizes failures to {:error, kind, message}" do
    assert {:error, :download, message} = GrammarPack.download(["no-such-language"])
    assert is_binary(message)
  end
end
