defmodule RetrievalNode.Memory.JournalEntry do
  @moduledoc "A row of `memory_journal`."
  use Ecto.Schema

  schema "memory_journal" do
    field :task_id, :integer
    field :at, :utc_datetime_usec, read_after_writes: true
    field :entry, :string
    field :source_task, :string
  end
end
