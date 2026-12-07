defmodule RetrievalNode.Chunking.GrammarPack do
  @moduledoc """
  Default `:grammar_pack_mod` (see `RetrievalNode.Chunking.Grammars`): the
  grammar-cache calls this app needs, on top of `tree_sitter_language_pack`.

  Since 2.0 the package has no process-global cache API: `download`,
  `downloaded_languages` and `cache_dir` are methods on an explicit
  `TreeSitterLanguagePack.Pack` handle. Each call here builds a default pack,
  which resolves the same cache directory (from `XDG_CACHE_HOME`, else the
  platform default) as the default pack the parser NIFs use, so grammars
  downloaded here are the ones `parser_set_language/2` later loads. Building
  a pack is cheap and these calls are rare (prefetch, `/healthz`).

  2.0 also returns failures as `{:error, %TreeSitterLanguagePack.Error{}}`;
  they are normalized back to the `{:error, kind, message}` shape
  `Grammars.prefetch/1` (and the prefetch task) expect.
  """

  alias TreeSitterLanguagePack.{Error, Pack}

  @doc "Languages already downloaded into the local grammar cache."
  @spec downloaded_languages() :: [String.t()]
  def downloaded_languages, do: Pack.downloaded_languages(Pack.new())

  @doc "Download the given languages into the local grammar cache."
  @spec download([String.t()]) :: {:ok, non_neg_integer()} | {:error, atom(), String.t()}
  def download(languages) when is_list(languages),
    do: Pack.new() |> Pack.download(languages) |> normalize()

  @doc "The effective grammar cache directory."
  @spec cache_dir() :: {:ok, String.t()} | {:error, atom(), String.t()}
  def cache_dir, do: Pack.new() |> Pack.cache_dir() |> normalize()

  defp normalize({:ok, _} = ok), do: ok
  defp normalize({:error, %Error{kind: kind, message: message}}), do: {:error, kind, message}
  defp normalize({:error, message}) when is_binary(message), do: {:error, :unknown, message}
end
