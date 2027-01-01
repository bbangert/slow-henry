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
    # A clone url may hold a password: see `shown_identifier/1`.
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
  The identifier of a source as it can be shown: without the password (or token) that a
  clone url may hold. A source from before `SourcesFile` refused it can also have a url
  without its host, like `https://me:password`: unless a port follows the colon, and then
  a path or nothing, all after `://` goes. (`https://me:123` can't be told from a port.)
  """
  @spec shown_identifier(t() | %{identifier: String.t()}) :: String.t()
  def shown_identifier(%{identifier: identifier}) do
    identifier
    |> hide_userinfo()
    |> String.replace(~r{\A([a-z]+://)(?!\[)[^/@:]*:(?!\d?\d?\d?\d?\d?(?:/|\z)).*}s, "\\1…")
  end

  @doc """
  A message without the passwords in its urls, as `shown_identifier/1` does for a whole
  url. Here one can also end at a quote or bracket, with more text or nothing after it.
  """
  @spec hide_password(String.t()) :: String.t()
  def hide_password(text) do
    text
    |> hide_userinfo()
    # Not at a space: a password can have one, and a text cut short is the smaller harm.
    |> String.replace(
      ~r{://(?!\[)[^\s/@:]*:(?!\d?\d?\d?\d?\d?(?:/|['"):](?:[\s.,:;)]|\z)|\z)).*}s,
      "://…"
    )
  end

  # Up to the last `@`, since a password may hold any character.
  defp hide_userinfo(text), do: String.replace(text, ~r{://.*@}s, "://…@")

  @doc """
  The bare-mirror directory slug for a git source: an explicit `config["mirror_slug"]`
  override, else the human `name`. Single source of truth for the slug rule shared by
  `Ingest.Workers.RepoSync` (writes) and `Ingest`/the MCP tools (reads).
  """
  @spec mirror_slug(t()) :: String.t()
  def mirror_slug(%__MODULE__{} = source),
    do: Map.get(source.config || %{}, "mirror_slug") || source.name
end
