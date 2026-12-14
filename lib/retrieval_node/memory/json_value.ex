defmodule RetrievalNode.Memory.JsonValue do
  @moduledoc """
  Ecto type for a jsonb column holding any JSON value (the `refs` column is a
  list, which Ecto's `:map` type refuses to dump). Values are validated as
  JSON-encodable by `RetrievalNode.Memory.Limits` before they get here.
  """
  use Ecto.Type

  @impl true
  def type, do: :map

  @impl true
  def cast(value), do: {:ok, value}

  @impl true
  def load(value), do: {:ok, value}

  @impl true
  def dump(value), do: {:ok, value}
end
