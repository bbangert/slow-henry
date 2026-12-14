defmodule RetrievalNode.Repo.Migrations.CreateMemoryTables do
  use Ecto.Migration

  @moduledoc """
  Shared agent-memory hub tables.

  Ids are `bigserial` integers here, not the repo's usual `binary_id`, on
  purpose: the memory tool contract (`forget`'s `id` / `replaced_by`, the ids
  returned by `remember` and `journal`) uses integers. The tables are new and
  empty, so plain (non-concurrent) index builds inside the migration
  transaction are fine. HNSW parameters match the current `chunks` index.
  """

  def up do
    execute """
    CREATE TABLE memories (
      id bigserial PRIMARY KEY,
      kind text NOT NULL,
      scope text,
      text text NOT NULL,
      refs jsonb NOT NULL DEFAULT '[]',
      embedding vector(384),
      tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', text)) STORED,
      board text NOT NULL,
      source_task text,
      created_at timestamptz NOT NULL DEFAULT now(),
      superseded_by bigint REFERENCES memories (id)
    )
    """

    execute """
    CREATE INDEX memories_embedding_idx ON memories
      USING hnsw (embedding vector_cosine_ops) WITH (m = 32, ef_construction = 200)
    """

    execute "CREATE INDEX memories_tsv_idx ON memories USING gin (tsv)"
    execute "CREATE INDEX memories_scope_live_idx ON memories (scope) WHERE superseded_by IS NULL"
    execute "CREATE INDEX memories_board_idx ON memories (board)"

    execute """
    CREATE TABLE memory_tasks (
      id bigserial PRIMARY KEY,
      board text NOT NULL,
      name text NOT NULL,
      started_at timestamptz NOT NULL DEFAULT now(),
      finished_at timestamptz,
      summary text,
      UNIQUE (board, name)
    )
    """

    execute """
    CREATE TABLE memory_journal (
      id bigserial PRIMARY KEY,
      task_id bigint NOT NULL REFERENCES memory_tasks (id),
      at timestamptz NOT NULL DEFAULT now(),
      entry text NOT NULL,
      source_task text
    )
    """

    execute "CREATE INDEX memory_journal_task_idx ON memory_journal (task_id, at)"

    execute """
    CREATE TABLE memory_devices (
      board text NOT NULL,
      id text NOT NULL,
      notes text NOT NULL,
      updated_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (board, id)
    )
    """

    execute """
    CREATE TABLE memory_captures (
      id bigserial PRIMARY KEY,
      path text NOT NULL,
      task_id bigint REFERENCES memory_tasks (id),
      meta jsonb NOT NULL DEFAULT '{}',
      board text NOT NULL,
      created_at timestamptz NOT NULL DEFAULT now()
    )
    """
  end

  def down do
    execute "DROP TABLE memory_captures"
    execute "DROP TABLE memory_devices"
    execute "DROP TABLE memory_journal"
    execute "DROP TABLE memory_tasks"
    execute "DROP TABLE memories"
  end
end
