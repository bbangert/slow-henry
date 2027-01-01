defmodule RetrievalNode.Repo.Migrations.IndexChunksPeople do
  use Ecto.Migration

  # For the `author`, `reviewer` and `involves` filters of `Search.HybridQuery`, whose
  # predicates these expressions repeat. Its vector leg reads every chunk that such a
  # filter matches, which without these is a scan of the whole table.
  #
  # Partial: only the pull requests, issues and releases of GitHub have these fields.
  # CONCURRENTLY, so that ingest goes on, which needs both of the following.
  @disable_ddl_transaction true
  @disable_migration_lock true

  # A build that was interrupted leaves an invalid index, or only the first one. Dropping
  # what is there lets the migration run again, which a server does at each start.
  def up do
    down()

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

  def down do
    for name <- [:chunks_author_idx, :chunks_reviewers_idx],
        do: drop_if_exists(index(:chunks, [], name: name, concurrently: true))
  end
end
