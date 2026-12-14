defmodule RetrievalNode.Memory.MemoryTask do
  @moduledoc "A row of `memory_tasks`, unique per (board, name)."
  use Ecto.Schema

  schema "memory_tasks" do
    field :board, :string
    field :name, :string
    field :started_at, :utc_datetime_usec, read_after_writes: true
    field :finished_at, :utc_datetime_usec
    field :summary, :string
  end
end
