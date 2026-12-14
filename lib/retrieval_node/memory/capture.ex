defmodule RetrievalNode.Memory.Capture do
  @moduledoc "A row of `memory_captures`."
  use Ecto.Schema

  schema "memory_captures" do
    field :path, :string
    field :task_id, :integer
    field :meta, :map, default: %{}
    field :board, :string
    field :created_at, :utc_datetime_usec, read_after_writes: true
  end
end
