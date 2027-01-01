defmodule RetrievalNode.Repo.Migrations.AddEmbeddingProfileToChunks do
  use Ecto.Migration

  # The vector space each chunk was embedded in (Embedding.profile/0). A
  # nullable column without a default is a catalog-only change: no table rewrite
  # and no backfill. NULL means Embedding.baseline_profile/0, the only space
  # that existed before this column.
  def change do
    alter table(:chunks) do
      add :embedding_profile, :text
    end
  end
end
