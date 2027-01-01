defmodule RetrievalNode.Repo.Migrations.IndexChunksPeople do
  use Ecto.Migration

  # For the `author`, `reviewer` and `involves` filters of `Search.HybridQuery`, whose
  # predicates these expressions repeat. They are there for the results more than for the
  # speed. Without them there are two plans: a scan of the whole table, or, the cheaper by
  # its estimate once the table is large, a walk of the HNSW index, which gives up after
  # `hnsw.max_scan_tuples` (20,000) rows. Of one reviewer's 100 chunks among 60,000 that
  # walk found 56. With them, the chunks that match are read and sorted: all 100, in 1 ms.
  #
  # Partial: only the pull requests, issues and releases of GitHub have these.
  # CONCURRENTLY, so that ingest goes on, which needs both of the following.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:chunks, ["lower(metadata->>'author')"],
             name: :chunks_author_idx,
             where: "(metadata->>'author') IS NOT NULL",
             concurrently: true
           )

    create index(:chunks, ["(lower((metadata->'reviewers')::text)::jsonb)"],
             name: :chunks_reviewers_idx,
             using: :gin,
             where: "(metadata->'reviewers') IS NOT NULL",
             concurrently: true
           )
  end
end
