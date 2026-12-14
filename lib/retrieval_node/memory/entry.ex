defmodule RetrievalNode.Memory.Entry do
  @moduledoc "A row of `memories`. All fields are set programmatically, never cast."
  use Ecto.Schema

  schema "memories" do
    field :kind, :string
    field :scope, :string
    field :text, :string
    field :refs, RetrievalNode.Memory.JsonValue, default: []
    field :embedding, Pgvector.Ecto.Vector, load_in_query: false
    field :tsv, RetrievalNode.EctoTypes.TsVector, writable: :never, load_in_query: false
    field :board, :string
    field :source_task, :string
    field :created_at, :utc_datetime_usec, read_after_writes: true
    field :superseded_by, :integer
  end
end
