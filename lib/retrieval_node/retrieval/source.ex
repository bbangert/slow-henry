defmodule RetrievalNode.Retrieval.Source do
  @moduledoc """
  A configured ingestion source — a git repo, a Jira project, or Google Drive —
  with its allow/deny policy and per-source config. `sync_states` points at it 1:1
  and `chunks` belong to it; deleting a source purges both.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "sources" do
    field :source_type, Ecto.Enum, values: [:git_repo, :jira_project, :drive_folder]
    field :name, :string
    # A clone url may hold a password: see `hide_password/1`.
    field :identifier, :string, redact: true
    field :policy, Ecto.Enum, values: [:allow, :deny], default: :allow
    field :active, :boolean, default: true
    field :config, :map, default: %{}

    has_many :chunks, RetrievalNode.Retrieval.Chunk
    has_one :sync_state, RetrievalNode.Retrieval.SyncState

    timestamps(type: :utc_datetime_usec)
  end

  @required [:source_type, :name, :identifier]
  @optional [:policy, :active, :config]

  @doc "True when the source is eligible to sync: active and policy `:allow`."
  @spec syncable?(t()) :: boolean()
  def syncable?(%__MODULE__{active: active, policy: policy}),
    do: active == true and policy == :allow

  def create_changeset(source, attrs) do
    source
    |> cast(attrs, @required ++ @optional)
    |> validate_required(@required)
    |> unique_constraint([:source_type, :identifier])
  end

  def update_changeset(source, attrs) do
    source
    |> cast(attrs, [:name, :policy, :active, :config])
  end

  @doc """
  `text`, an identifier or a message with one in it, without the password (or token)
  that a clone url may hold. Whatever is shown or logged goes through here. Takes
  everything up to the last `@`, since a password may hold any character. A source from
  before `SourcesFile` refused it can also have a url without its host, like
  `https://me:password`: there, all that follows `://` goes.
  """
  @spec hide_password(String.t()) :: String.t()
  def hide_password(text) do
    text
    |> String.replace(~r{://.*@}s, "://…@")
    # After the host and a colon, something else than a port that is followed by a path, a
    # quote or bracket, or nothing. Not by a space: a password can have one, and a text
    # that is cut short is the smaller harm.
    |> String.replace(~r{://[^\s/@:\[]*:(?!\d?\d?\d?\d?\d?(?:/|['"):](?!\w)|\z)).*}s, "://…")
  end

  @doc """
  The bare-mirror directory slug for a git source: an explicit `config["mirror_slug"]`
  override, else the human `name`. Single source of truth for the slug rule shared by
  `Ingest.Workers.RepoSync` (writes) and `Ingest`/the MCP tools (reads).
  """
  @spec mirror_slug(t()) :: String.t()
  def mirror_slug(%__MODULE__{} = source),
    do: Map.get(source.config || %{}, "mirror_slug") || source.name
end
