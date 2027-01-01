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

  # What may stand between `://` (and a hidden user) and the path: a name or an address,
  # and a port. Anything else may be a password whose host was forgotten, as in
  # `https://me:password`. (`https://me:123` can't be told from a port.) Only a url of
  # this machine, `file:///path`, has nothing there.
  @host "(?:…@)?(?:[[][0-9A-Fa-f:.]+[]]|[A-Za-z0-9][A-Za-z0-9._-]*)(?::[0-9]{0,5})?"
  @after_scheme "(?:(?<=file://)/|#{@host}(?:/|\\z))"
  @url_with_host Regex.compile!("\\A[a-z]+://#{@after_scheme}")
  # In a message, where no quote or space is taken for the end of a url without a path: a
  # password can hold either, and a text cut short is the smaller harm.
  @url_without_host Regex.compile!("://(?!#{@after_scheme}).*", "s")

  @doc "Whether a clone url names its host, or is a `file:///path`."
  @spec host?(String.t()) :: boolean()
  def host?(url) do
    url = hide_userinfo(url)

    String.match?(url, @url_with_host) and
      ipv6?(Regex.run(~r{\A[a-z]+://(?:…@)?[[](.*?)[]]}, url))
  end

  defp ipv6?(nil), do: true

  defp ipv6?([_url, address]),
    do: match?({:ok, _}, address |> String.to_charlist() |> :inet.parse_ipv6strict_address())

  @doc """
  The identifier of a source as it can be shown: without the password (or token) that a
  clone url may hold. Of one without a proper host, which `SourcesFile` refuses but once
  accepted, only the scheme is left.
  """
  @spec shown_identifier(t() | %{identifier: String.t()}) :: String.t()
  def shown_identifier(%{identifier: identifier}) do
    case String.split(identifier, "://", parts: 2) do
      [scheme, _rest] ->
        if host?(identifier), do: hide_userinfo(identifier), else: scheme <> "://…"

      [_no_url] ->
        identifier
    end
  end

  @doc "A message without the passwords in its urls, by the rule of `shown_identifier/1`."
  @spec hide_password(String.t()) :: String.t()
  def hide_password(text),
    do: text |> hide_userinfo() |> String.replace(@url_without_host, "://…")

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
