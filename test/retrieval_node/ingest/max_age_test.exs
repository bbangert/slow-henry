defmodule RetrievalNode.Ingest.MaxAgeTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Ingest.MaxAge

  test "a number from 1 to 999 and a unit" do
    for good <- ~w(1d 30d 8w 18m 2y 999y), do: assert(MaxAge.valid?(good), good)

    for bad <- ["", "0d", "1000d", "2", "y", "-1y", "1.5y", "2 y", "2Y", "2y\n", 2, nil],
        do: refute(MaxAge.valid?(bad), inspect(bad))
  end

  test "the cutoff is a midnight that compares as text with GitHub's times" do
    cutoff = &MaxAge.cutoff(%{"max_age" => &1}, ~D[2024-03-31])
    assert cutoff.("30d") == "2024-03-01T00:00:00Z"
    assert cutoff.("2w") == "2024-03-17T00:00:00Z"
    # The last day of a shorter month.
    assert cutoff.("1m") == "2024-02-29T00:00:00Z"
    assert cutoff.("2y") == "2022-03-31T00:00:00Z"
    assert cutoff.("999y") == "1025-03-31T00:00:00Z"
    assert MaxAge.cutoff(%{}) == ""
  end
end
