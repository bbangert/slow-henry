defmodule RetrievalNode.Ingest.PathFilter do
  @moduledoc """
  `.gitignore`-style path exclusion for git sources (`exclude` in a `[[git]]`
  table of `sources.toml`):

      exclude = ["homeassistant/components/*", "!homeassistant/components/cloud"]

    * patterns are anchored at the repo root (a leading `/` is optional);
    * `*` matches within one path segment and `?` one character of it;
    * `**` as a whole segment matches any number of them (`**/fixtures` also
      matches `fixtures` at the root); elsewhere it is a plain `*`, as in git;
    * everything else is literal, `[` and `]` included;
    * a pattern that matches a directory covers everything below it;
    * `!pattern` re-includes what an earlier pattern excluded — unlike git,
      even below an excluded directory, which is what keeps
      `homeassistant/components/cloud` in the example;
    * the last pattern that matches a path decides.
  """

  @type t :: [{:exclude | :include, Regex.t()}]

  @doc "Compiles `valid?/1` patterns. An empty list excludes nothing."
  @spec compile([String.t()]) :: t()
  def compile(patterns) do
    Enum.map(patterns, fn
      "!" <> glob -> {:include, to_regex(glob)}
      glob -> {:exclude, to_regex(glob)}
    end)
  end

  @doc "Whether `path` is excluded."
  @spec excluded?(t(), String.t()) :: boolean()
  def excluded?(filter, path) do
    Enum.reduce(filter, false, fn {kind, regex}, excluded ->
      if Regex.match?(regex, path), do: kind == :exclude, else: excluded
    end)
  end

  @doc """
  Whether `patterns` is a list of patterns that could match a path: one that can't
  (`./docs`, `a//b`, `!!docs`, a stray space) would silently exclude nothing.
  """
  @spec valid?(term()) :: boolean()
  def valid?(patterns), do: is_list(patterns) and Enum.all?(patterns, &valid_pattern?/1)

  defp valid_pattern?("!!" <> _), do: false

  defp valid_pattern?(pattern) when is_binary(pattern) do
    segments =
      pattern |> String.replace_prefix("!", "") |> String.trim("/") |> String.split("/")

    Enum.all?(segments, &(String.trim(&1) not in ["", ".", ".."])) and
      String.trim(pattern) == pattern
  end

  defp valid_pattern?(_), do: false

  # `\A<glob>(/.*)?\z`: the path itself, or anything below it.
  # sobelow: literals are escaped and only the wildcards below are generated, from
  # patterns the operator wrote.
  # sobelow_skip ["DOS.Regex"]
  defp to_regex(glob) do
    body = glob |> String.trim("/") |> String.split("/") |> segments()
    Regex.compile!("\\A" <> body <> "(?:/.*)?\\z", "su")
  end

  defp segments(["**"]), do: ".+"
  defp segments(["**" | rest]), do: "(?:[^/]+/)*" <> segments(rest)
  defp segments([segment]), do: segment(segment)
  defp segments([segment | rest]), do: segment(segment) <> "/" <> segments(rest)

  defp segment(segment) do
    ~r{\*+|\?|[^*?]+}
    |> Regex.scan(segment)
    |> Enum.map_join(fn
      ["*" <> _] -> "[^/]*"
      ["?"] -> "[^/]"
      [literal] -> Regex.escape(literal)
    end)
  end
end
