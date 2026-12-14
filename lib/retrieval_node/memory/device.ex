defmodule RetrievalNode.Memory.Device do
  @moduledoc "A row of `memory_devices`, keyed by (board, id)."
  use Ecto.Schema

  @primary_key false
  schema "memory_devices" do
    field :board, :string, primary_key: true
    field :id, :string, primary_key: true
    field :notes, :string
    field :updated_at, :utc_datetime_usec, read_after_writes: true
  end
end
