defmodule RetrievalNode.Ingest.SyncCursor do
  @moduledoc """
  A git source's `sync_states` row, which more than one worker writes at the same
  time: `RepoSync` and the workers that index what GitHub holds beside the code
  (`GitHubDocs`).

  Every top-level key of its `cursor` belongs to one worker. A worker writes only
  its own keys, each time in one statement, so it never puts back a value of
  another's that it read earlier.
  """

  import Ecto.Query

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.SyncState

  @doc "The source's sync state, created when there is none."
  @spec state!(binary()) :: Ecto.Schema.t()
  def state!(source_id) do
    Repo.insert!(%SyncState{source_id: source_id, cursor: %{}, status: :idle},
      on_conflict: :nothing,
      conflict_target: :source_id
    )

    Repo.get_by!(SyncState, source_id: source_id)
  end

  @doc "The value of `key`, nil when there is none."
  @spec get(binary(), String.t()) :: term()
  def get(source_id, key) do
    case Repo.get_by(SyncState, source_id: source_id) do
      %{cursor: %{^key => value}} -> value
      _ -> nil
    end
  end

  @doc "Sets the keys of `values`, and leaves the others as they are."
  @spec put!(binary(), map()) :: :ok
  def put!(source_id, values) do
    merge =
      from s in SyncState,
        update: [
          set: [
            cursor: fragment("coalesce(?, '{}'::jsonb) || EXCLUDED.cursor", s.cursor),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]

    Repo.insert!(%SyncState{source_id: source_id, cursor: values, status: :idle},
      on_conflict: merge,
      conflict_target: :source_id
    )

    :ok
  end

  @doc "Removes `key`."
  @spec delete!(binary(), String.t()) :: :ok
  def delete!(source_id, key) do
    Repo.update_all(
      from(s in SyncState,
        where: s.source_id == ^source_id,
        update: [
          set: [cursor: fragment("? - ?::text", s.cursor, ^key), updated_at: ^DateTime.utc_now()]
        ]
      ),
      []
    )

    :ok
  end
end
