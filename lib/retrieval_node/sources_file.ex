defmodule RetrievalNode.SourcesFile do
  @moduledoc """
  `sources.toml` is the source of truth for the git repos, Jira projects and
  Google Docs that are indexed. It is git-ignored (it names private repos);
  `sources.example.toml` is the template.

      [[git]]
      name = "adr"                                  # display name; sets the mirror slug at creation
      url = "https://github.com/my-org/adr.git"     # clone URL (the source identity)
      # active = false                              # keep indexed chunks, stop syncing
      # exclude = ["docs/*", "!docs/adr"]           # paths not to index (Ingest.PathFilter)
      # pull_requests = true                        # also index merged PRs (github.com; default false)
      # open_pull_requests = true                   # and the open ones, drafts included (default false)
      # bot_pull_requests = true                    # and the open ones of bots (default false)
      # issues = true                               # also index issues, open and closed (github.com; default false)
      # releases = true                             # also index published releases (github.com; default false)
      # max_age = "2y"                              # only PRs merged, issues closed, either open and updated, or releases published, since

      [[jira]]
      project = "ENG"                               # project key (the source identity)
      # active = false
      # assignee = true                             # also index the assignee (default false)
      # reporter = true                             # also index the reporter (default false)
      # parent = true                               # also index the parent / epic (default false)

      [drive]                                       # one table: there is one Drive source
      my_drive = true                               # Docs the account owns (default true)
      shared_with_me = false                        # Docs shared directly with it (default false)
      include = ["0AbC...", "1xYz..."]              # shared drives and folders, by id
      # active = false

      [[drive.include_labels]]                      # only Docs that pass every filter
      label = "Classification"                      # title of a Drive label
      values = ["Public", "Internal"]               # the choices that pass (default none)
      unlabeled = true                              # so do Docs without it (default false)

  Credentials are not in the file: see `Ingest.Jira` and `Ingest.Drive`. An
  entry without them is still registered; its syncs are cancelled with a
  warning naming the missing variables.

  `[drive]` is the scope of the single Drive source (`Ingest.DrivePolicy`), kept
  in its `config`. Changing it queues a sync (or leaves it to the next one, when
  one is running), which indexes what came into scope and drops what left it.
  Drive used to be one source per folder id, none of which restricted anything:
  when there is no `drive:me` source yet, one of those is **converted** into it,
  keeping its chunks, and any other is deactivated like a source that is not in
  the file.

  A git `name` becomes the mirror directory and the `repo` slug on chunks (and in
  MCP `list_repos`) when the source is created. Renaming a source later only
  changes its display name: the original slug is pinned in
  `config["mirror_slug"]`. A new entry may not reuse any existing git source's
  slug (a changed url is a new source, so it needs a new name). The only parts
  of `config` managed from the file are a git source's options (`exclude`), a
  Jira project's optional fields (`Ingest.Jira.optional_fields/0`) and the Drive
  scope.

  `apply/1` aligns the `sources` table with the file:

    * an entry with no matching source is **added** and gets its first sync;
    * a known one whose name, `active` flag, git options, optional Jira fields or
      Drive scope differ is **updated**; re-activation, or a change of options,
      fields or scope, triggers a sync (which finds out what changed by itself,
      so one that was already running loses nothing: the next one does);
    * a source of a **managed type** that is in the database but no longer in
      the file is **deactivated** — never deleted, so its chunks stay
      searchable and putting it back resumes from its cursor.

  Git is always managed. Jira and Drive are each managed only while the file
  has at least one table of that type, so a file that never mentions them
  leaves sources registered by `mix rn.seed` alone. It follows that removing
  the last `[[jira]]` table or `[drive]` deactivates nothing: keep the table
  with `active = false` instead.
  """

  import Ecto.Query

  alias RetrievalNode.GitHub
  alias RetrievalNode.Ingest.{Jira, MaxAge, PathFilter}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source

  # The `[[git]]` options kept in `config`. One left at its default has no key.
  @git_options ~w(exclude pull_requests open_pull_requests bot_pull_requests issues releases max_age)
  @git_booleans ~w(pull_requests open_pull_requests bot_pull_requests issues releases)
  # Those read from GitHub.
  @git_github ~w(pull_requests issues releases)
  # {option, those without any of which it has no effect}
  @git_needs [
    {"open_pull_requests", ["pull_requests"]},
    {"bot_pull_requests", ["open_pull_requests"]},
    {"max_age", @git_github}
  ]

  @max_bytes 1_000_000
  @decode_ms :timer.seconds(10)
  @default_path "sources.toml"
  @always_managed [:git_repo]
  # One optional leading dot (GitHub's org-profile repo is `.github`), then an
  # alphanumeric: `.`, `..`, `./x` and `../x` stay rejected. The name is also the
  # default mirror slug; GitMirror.mirror_path/1 adds Path.safe_relative/1.
  @name_format ~r/\A\.?[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @url_schemes ~w(https:// http:// ssh:// git:// file://)
  # For a message, without the `://` that `Source.hide_password/1` looks for.
  @scheme_names "https, http, ssh, git or file (like https://host/path)"
  # Also keeps the key safe to interpolate into JQL.
  @project_format ~r/\A[A-Z][A-Z0-9_]*\z/
  @drive_id_format ~r/\A[A-Za-z0-9_-]+\z/
  @drive_identifier "drive:me"
  # Section => what its identifier is called, for error messages.
  @sections [{"git", "url"}, {"jira", "project"}]

  @typedoc "A source as the file wants it: git has `options`, Jira `fields`, Drive a `config`."
  @type entry :: %{
          required(:source_type) => :git_repo | :jira_project | :drive_folder,
          required(:identifier) => String.t(),
          required(:name) => String.t(),
          required(:active) => boolean(),
          optional(:config) => map(),
          optional(:options) => map(),
          optional(:fields) => [String.t()]
        }
  @type change ::
          {:add, entry()}
          | {:update, Source.t(), entry()}
          | {:deactivate, Source.t()}
          | {:unchanged, Source.t()}

  @doc "The file to read: `SOURCES_FILE` if set, else `sources.toml`."
  def default_path, do: System.get_env("SOURCES_FILE") || @default_path

  @doc "The options of a `[[git]]` table."
  @spec git_options() :: [String.t()]
  def git_options, do: @git_options

  @doc "Whether a file with this content would be read."
  @spec fits?(binary()) :: boolean()
  def fits?(body), do: byte_size(body) <= @max_bytes

  @doc "Reads and validates the file."
  @spec load(Path.t()) :: {:ok, [entry()]} | {:error, String.t()}
  def load(path) do
    with {:ok, body} <- read(path), do: decode(path, body)
  end

  @doc """
  Validates the content of the file at `path`. Like every message about the file, an
  error doesn't show a password written in a url.
  """
  @spec decode(Path.t(), binary()) :: {:ok, [entry()]} | {:error, String.t()}
  def decode(path, body) do
    with {:ok, doc} <- toml(path, body),
         {:ok, entries} <- parse(doc) do
      {:ok, entries}
    else
      {:error, message} -> {:error, Source.hide_password(message)}
    end
  end

  @doc "Validates an already-decoded TOML document."
  @spec parse(map()) :: {:ok, [entry()]} | {:error, String.t()}
  def parse(doc) do
    with :ok <- known_sections(doc),
         {:ok, sections} <- map_while(@sections, &section(doc, &1)),
         {:ok, drive} <- drive(doc),
         :ok <- storable(doc) do
      {:ok, Enum.concat(sections) ++ drive}
    end
  end

  # Valid in TOML (as an escape) but not in the database: the file would be there and
  # could not be applied.
  defp storable(doc), do: if(nul?(doc), do: {:error, "a NUL character in a value"}, else: :ok)

  defp nul?(text) when is_binary(text), do: String.contains?(text, <<0>>)
  defp nul?(list) when is_list(list), do: Enum.any?(list, &nul?/1)
  defp nul?(%{} = map) when not is_struct(map), do: map |> Map.values() |> nul?()
  defp nul?(_value), do: false

  @doc """
  What `apply/1` would do, without writing anything. Errors when an added
  entry's name is already the mirror slug of an existing git source, and without any
  entry: an empty file is more likely a mistake than the wish to deactivate everything.
  """
  @spec plan([entry()]) :: {:ok, [change()]} | {:error, String.t()}
  def plan([]),
    do: {:error, "no sources in the file (to stop syncing one, set `active = false`)"}

  def plan(entries) do
    managed = Enum.uniq(@always_managed ++ Enum.map(entries, & &1.source_type))
    existing = Repo.all(from s in Source, where: s.source_type in ^managed)
    by_key = existing |> Map.new(&{{&1.source_type, &1.identifier}, &1}) |> adopt_drive()
    wanted = MapSet.new(entries, &{&1.source_type, &1.identifier})

    planned = Enum.map(entries, &plan_entry(&1, by_key))
    kept = for {:update, s, _entry} <- planned, do: s.id

    retired =
      for s <- existing,
          s.active and s.id not in kept,
          not MapSet.member?(wanted, {s.source_type, s.identifier}),
          do: {:deactivate, s}

    with :ok <- check_slugs(planned, existing) do
      {:ok, planned ++ retired}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, "the database can't be read (#{inspect(error.__struct__)})"}
  end

  defp plan_entry(entry, by_key) do
    case Map.fetch(by_key, {entry.source_type, entry.identifier}) do
      :error -> {:add, entry}
      {:ok, s} -> if same?(s, entry), do: {:unchanged, s}, else: {:update, s, entry}
    end
  end

  # Without a `drive:me` source, a per-folder one from before `[drive]` stands in
  # for it: an active one before an inactive one, either before one that is
  # denied, then the oldest.
  defp adopt_drive(by_key) do
    legacy = for {{:drive_folder, _id}, s} <- by_key, do: s

    if legacy == [] or is_map_key(by_key, {:drive_folder, @drive_identifier}) do
      by_key
    else
      adopted =
        legacy
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.min_by(&{&1.policy != :allow, not &1.active})

      Map.put(by_key, {:drive_folder, @drive_identifier}, adopted)
    end
  end

  defp same?(s, e) do
    s.identifier == e.identifier and s.name == e.name and s.active == e.active and
      not config_changed?(s, e)
  end

  defp config_changed?(s, %{fields: fields}), do: Jira.enabled_fields(s.config) != fields
  defp config_changed?(s, %{options: options}), do: git_options(s) != options
  defp config_changed?(s, %{config: scope}), do: s.config != scope
  defp config_changed?(_source, _entry), do: false

  defp git_options(source), do: Map.take(source.config || %{}, @git_options)

  defp check_slugs(planned, existing) do
    by_slug =
      for %{source_type: :git_repo} = s <- existing, into: %{}, do: {Source.mirror_slug(s), s}

    Enum.find_value(planned, :ok, fn
      {:add, %{source_type: :git_repo} = e} -> slug_conflict(e, Map.get(by_slug, e.name))
      _ -> nil
    end)
  end

  defp slug_conflict(_entry, nil), do: nil

  defp slug_conflict(e, s) do
    state = if s.active, do: "active", else: "inactive"

    {:error,
     "name #{inspect(e.name)} is already the mirror slug of #{Source.shown_identifier(s)} " <>
       "(#{state}); a changed url is a new source, so give it a new name"}
  end

  @doc """
  Applies `plan/1` in one transaction. The sync job for every added or
  re-activated source is inserted (via `Inventory.enqueue_sync/1`) inside that
  same transaction, so a failed enqueue rolls the source writes back. A source
  with `policy: :deny` is written but not enqueued. Requires a running Oban instance.
  """
  @spec apply([entry()]) :: {:ok, [change()]} | {:error, String.t()}
  def apply(entries) do
    case Repo.transaction(fn -> plan_and_write!(entries) end) do
      {:ok, changes} -> {:ok, changes}
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, reason} -> {:error, not_written(reason)}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error, Ecto.StaleEntryError] ->
      {:error, not_written(error)}
  end

  # One at a time, with the plan: `mix rn.sources` can run beside the server.
  defp plan_and_write!(entries) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext('sources_file'))")

    case plan(entries) do
      {:ok, changes} ->
        Enum.each(changes, &write_and_enqueue!/1)
        changes

      {:error, message} ->
        Repo.rollback(message)
    end
  end

  # Only the kind of error: a changeset, like the message of some exceptions, holds the
  # whole source, its url included.
  defp not_written(%struct{}), do: "not written to the database (#{inspect(struct)})"
  defp not_written(_reason), do: "not written to the database"

  defp write_and_enqueue!(change) do
    case write(change) do
      {:ok, source} -> if needs_sync?(change), do: enqueue!(source)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp write({:add, e}) do
    %Source{}
    |> Source.create_changeset(%{
      source_type: e.source_type,
      identifier: e.identifier,
      name: e.name,
      active: e.active,
      config: put_config(%{}, e)
    })
    # The log would hold the url.
    |> Repo.insert(log: false)
  end

  defp write({:update, s, e}) do
    config = put_config(s.config || %{}, e)

    config =
      case pinned_slug(s, e) do
        nil -> config
        slug -> Map.put(config, "mirror_slug", slug)
      end

    # The identifier only differs when a Drive source is converted.
    s
    |> Source.update_changeset(%{name: e.name, active: e.active, config: config})
    |> Ecto.Changeset.put_change(:identifier, e.identifier)
    |> Repo.update()
  end

  defp write({:deactivate, s}),
    do: s |> Source.update_changeset(%{active: false}) |> Repo.update()

  defp write({:unchanged, s}), do: {:ok, s}

  # Sets the config keys the file owns, which for Drive are all of them.
  defp put_config(_config, %{config: scope}), do: scope

  defp put_config(config, %{fields: fields}) do
    config |> Map.drop(Jira.optional_fields()) |> Map.merge(Map.from_keys(fields, true))
  end

  defp put_config(config, %{options: options}),
    do: config |> Map.drop(@git_options) |> Map.merge(options)

  defp put_config(config, _entry), do: config

  defp needs_sync?({:add, e}), do: e.active

  defp needs_sync?({:update, s, e}),
    do: e.active and (not s.active or config_changed?(s, e))

  defp needs_sync?(_), do: false

  defp enqueue!(source) do
    case Inventory.enqueue_sync(source) do
      {:ok, _job} -> :ok
      {:error, :ineligible} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "One human-readable line for a planned or applied change."
  @spec describe_change(change()) :: String.t()
  def describe_change(change), do: change |> describe() |> Source.hide_password()

  defp describe({:add, e}),
    do: "+ #{e.name} (#{e.identifier})#{if e.active, do: ", first sync", else: ", inactive"}"

  defp describe({:update, s, e} = change) do
    diffs =
      [
        s.identifier != e.identifier &&
          "converted from #{s.identifier}, keeping the chunks of Docs in scope",
        s.name != e.name && rename(s, e),
        s.active != e.active && "active #{s.active} -> #{e.active}",
        config_changed?(s, e) && config_diff(s, e),
        needs_sync?(change) && sync_note(s)
      ]
      |> Enum.filter(& &1)

    "~ #{e.name}: #{Enum.join(diffs, ", ")}"
  end

  defp describe({:deactivate, %{source_type: :drive_folder} = s}) do
    "- #{s.name} (#{s.identifier}): replaced by [drive], deactivated. Its chunks are kept and " <>
      "stay searchable next to the same Docs indexed by [drive]"
  end

  defp describe({:deactivate, s}),
    do: "- #{s.name}: not in file, deactivated (chunks kept)"

  defp describe({:unchanged, s}), do: "= #{s.name}"

  # Converted from the format before `[drive]`, which had no scope to compare with.
  defp config_diff(%{identifier: id}, %{config: _scope, identifier: other}) when id != other,
    do: "new scope"

  defp config_diff(s, %{config: scope}) do
    old = s.config || %{}

    flags =
      for key <- ~w(my_drive shared_with_me),
          old[key] != scope[key],
          do: "#{key} #{option(old[key])} -> #{option(scope[key])}"

    {before, now} = {old["include"] || [], scope["include"]}
    include = Enum.map(now -- before, &"+#{&1}") ++ Enum.map(before -- now, &"-#{&1}")
    include = if include == [], do: [], else: ["include #{Enum.join(include, " ")}"]
    Enum.join(flags ++ include ++ filters_diff(old, scope), ", ")
  end

  defp config_diff(s, %{fields: fields}),
    do: "fields #{inspect(Jira.enabled_fields(s.config))} -> #{inspect(fields)}"

  defp config_diff(s, %{options: options}) do
    current = git_options(s)

    for(
      key <- @git_options,
      current[key] != options[key],
      do: "#{key} #{option(current[key])} -> #{option(options[key])}"
    )
    |> Enum.join(", ")
  end

  # A filter that goes away widens what is indexed, so each is named.
  defp filters_diff(old, new) do
    [old, new] = for c <- [old, new], do: Map.new(c["include_labels"] || [], &{&1["label"], &1})

    for label <- Enum.uniq(Map.keys(old) ++ Map.keys(new)),
        old[label] != new[label],
        do: "label filter #{inspect(label)}: #{passing(old[label])} -> #{passing(new[label])}"
  end

  defp passing(nil), do: "none"

  defp passing(filter) do
    unlabeled = if filter["unlabeled"], do: ["Docs without it"], else: []
    Enum.join(Enum.map(filter["values"], &inspect/1) ++ unlabeled, " or ")
  end

  defp option(nil), do: "unset"
  defp option(value), do: inspect(value)

  defp sync_note(%{policy: :allow}), do: "sync"
  defp sync_note(%{policy: policy}), do: "not synced (policy #{policy})"

  defp rename(s, e) do
    case pinned_slug(s, e) do
      nil -> "name #{s.name} -> #{e.name}"
      slug -> "name #{s.name} -> #{e.name} (slug #{inspect(slug)} kept)"
    end
  end

  # The slug an update pins into `config["mirror_slug"]`, or `nil` when the name
  # is unchanged or a slug is already pinned.
  defp pinned_slug(%Source{source_type: :git_repo} = s, e) do
    if s.name != e.name and is_nil(Map.get(s.config || %{}, "mirror_slug")),
      do: Source.mirror_slug(s)
  end

  defp pinned_slug(%Source{}, _entry), do: nil

  # --- reading / validation ---

  # sobelow: `path` is the operator's SOURCES_FILE / sources.toml (or the
  # `mix rn.sources --file` argument), never request input.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "The content of the file, which must be an ordinary one: reading a pipe never ends."
  @spec read(Path.t()) :: {:ok, binary()} | {:error, String.t()}
  def read(path) do
    with {:ok, %{type: :regular, size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, body} when byte_size(body) <= @max_bytes <- read_start(path) do
      {:ok, body}
    else
      {:ok, too_large} when is_binary(too_large) or too_large.type == :regular ->
        {:error, "cannot read #{path}: larger than 1 MB"}

      {:ok, %{type: type}} ->
        {:error, "cannot read #{path}: not a file but a #{type}"}

      {:error, :enoent} ->
        {:error, "cannot read #{path}: no such file (start from sources.example.toml)"}

      {:error, reason} ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  # No more than it takes to see that it is too large: it can grow at any time.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_start(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)) do
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      result -> result
    end
  end

  defp toml(path, body) do
    if String.valid?(body) do
      case decode_toml(body) do
        {:ok, doc} -> {:ok, doc}
        {:error, {:invalid_toml, reason}} -> {:error, "#{path}: #{invalid_toml(reason)}"}
        {:error, _reason} -> {:error, "#{path}: not valid TOML"}
      end
    else
      {:error, "#{path}: not UTF-8 text"}
    end
  end

  # In a process of its own, because the library crashes on some input (like an escape
  # that isn't hexadecimal), which would take the caller along and quote the file in the
  # reason. The result is the exit reason, which nobody logs.
  defp decode_toml(body) do
    {pid, ref} =
      spawn_monitor(fn ->
        result =
          try do
            Toml.decode(body)
          rescue
            _error -> {:error, :crashed}
          end

        exit({__MODULE__, result})
      end)

    receive do
      {:DOWN, ^ref, :process, _pid, {__MODULE__, result}} -> result
      {:DOWN, ^ref, :process, _pid, _reason} -> {:error, :crashed}
    after
      @decode_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        {:error, :timeout}
    end
  end

  # Only where: the library's message quotes what it found there.
  defp invalid_toml(reason) do
    case Regex.run(~r/ on line (\d+)/, reason) do
      [_, line] -> "not valid TOML, see line #{line}"
      nil -> "not valid TOML"
    end
  end

  defp known_sections(doc) do
    case Map.keys(doc) -- ["drive" | Enum.map(@sections, &elem(&1, 0))] do
      [] -> :ok
      unknown -> {:error, "unknown section(s) #{Enum.join(unknown, ", ")}"}
    end
  end

  defp section(doc, {name, identifier_label}) do
    with {:ok, raw} <- tables(doc, name),
         {:ok, entries} <- map_while(Enum.with_index(raw, 1), &positioned(name, &1)),
         # Jira names derive from the project, so check identifiers first.
         :ok <- unique(entries, :identifier, identifier_label),
         :ok <- unique(entries, :name, "name") do
      {:ok, entries}
    end
  end

  defp tables(doc, name) do
    case Map.get(doc, name, []) do
      list when is_list(list) -> {:ok, list}
      _ -> {:error, "`#{name}` must be an array of tables ([[#{name}]])"}
    end
  end

  defp positioned(section, {item, i}) do
    case entry(section, item) do
      {:ok, e} -> {:ok, e}
      {:error, msg} -> {:error, "[[#{section}]] ##{i}: #{msg}"}
    end
  end

  # Maps over `list`, stopping at the first `{:error, _}`.
  defp map_while(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  # What is wrong with the options about GitHub, nil if nothing.
  defp github_error(item, url) do
    not_boolean = Enum.find(@git_booleans, &(not is_boolean(Map.get(item, &1, false))))
    on? = &(item[&1] == true)
    unmet = Enum.find(@git_needs, fn {option, any} -> item[option] && not Enum.any?(any, on?) end)
    github = Enum.find(@git_github, on?)

    cond do
      not_boolean ->
        "`#{not_boolean}` must be true or false"

      not MaxAge.valid?(Map.get(item, "max_age", "1y")) ->
        "`max_age` must be a number from 1 to 999 and d, w, m or y, like \"2y\""

      unmet ->
        "`#{elem(unmet, 0)}` needs " <> Enum.map_join(elem(unmet, 1), " or ", &"`#{&1} = true`")

      github && is_nil(GitHub.repo(url)) ->
        "`#{github}` needs a github.com url"

      true ->
        nil
    end
  end

  defp entry("git", %{"name" => name, "url" => url} = item)
       when is_binary(name) and is_binary(url) do
    cond do
      not Regex.match?(@name_format, name) ->
        {:error, "invalid name #{inspect(name)}"}

      not Enum.any?(@url_schemes, &String.starts_with?(url, &1)) ->
        # Not quoted: without a known scheme a password in it can't be told apart.
        {:error, "invalid url for #{inspect(name)}, its scheme must be #{@scheme_names}"}

      not Source.host?(url) ->
        {:error,
         "invalid url for #{inspect(name)}, it needs a host, with nothing after it but a port, " <>
           "and a password can only be in an https one (with / as %2F)"}

      not PathFilter.valid?(Map.get(item, "exclude", [])) ->
        {:error, "`exclude` must be a list of path patterns"}

      error = github_error(item, url) ->
        {:error, error}

      true ->
        options =
          item |> Map.take(@git_options) |> Map.reject(fn {_key, v} -> v in [[], false] end)

        with {:ok, entry} <- build(item, ~w(name url) ++ @git_options, :git_repo, url, name),
             do: {:ok, Map.put(entry, :options, options)}
    end
  end

  defp entry("git", _), do: {:error, "`name` and `url` are required strings"}

  defp entry("jira", %{"project" => project} = item) when is_binary(project) do
    options = Jira.optional_fields()

    cond do
      not Regex.match?(@project_format, project) ->
        {:error, "invalid project key #{inspect(project)} (e.g. \"ENG\")"}

      option = Enum.find(options, &(not is_boolean(Map.get(item, &1, false)))) ->
        {:error, "`#{option}` must be true or false"}

      true ->
        with {:ok, entry} <-
               build(item, ["project" | options], :jira_project, project, "Jira: #{project}") do
          {:ok, Map.put(entry, :fields, Enum.filter(options, &(item[&1] == true)))}
        end
    end
  end

  defp entry("jira", _), do: {:error, "`project` is a required string"}

  defp drive(doc) do
    case Map.get(doc, "drive") do
      nil ->
        {:ok, []}

      %{} = table ->
        case drive_entry(table) do
          {:ok, entry} -> {:ok, [entry]}
          {:error, msg} -> {:error, "[drive]: #{msg}"}
        end

      # `[[drive]]` with a `folder`, the format before this one.
      _ ->
        {:error,
         "`drive` must be one table ([drive], with my_drive, shared_with_me and include), " <>
           "not [[drive]] per folder: see \"Coming from [[drive]]\" in deploy/README.md"}
    end
  end

  defp drive_entry(table) do
    my_drive = Map.get(table, "my_drive", true)
    shared = Map.get(table, "shared_with_me", false)
    include = Map.get(table, "include", [])

    keys = ~w(my_drive shared_with_me include include_labels)

    with {:ok, entry} <- build(table, keys, :drive_folder, @drive_identifier, "Google Drive"),
         :ok <- drive_flags(my_drive, shared),
         :ok <- drive_include(include),
         {:ok, filters} <- label_filters(Map.get(table, "include_labels", [])) do
      if my_drive or shared or include != [] do
        config = %{
          "my_drive" => my_drive,
          "shared_with_me" => shared,
          "include" => Enum.sort(include)
        }

        {:ok, Map.put(entry, :config, Map.merge(config, label_config(filters)))}
      else
        {:error, "nothing to index: my_drive and shared_with_me are off, and include is empty"}
      end
    end
  end

  defp drive_flags(my_drive, shared) do
    if is_boolean(my_drive) and is_boolean(shared),
      do: :ok,
      else: {:error, "`my_drive` and `shared_with_me` must be true or false"}
  end

  defp drive_include(include) when is_list(include) do
    case Enum.reject(include, &drive_id?/1) do
      [] -> if Enum.uniq(include) == include, do: :ok, else: {:error, "duplicate id in `include`"}
      [id | _] -> {:error, "invalid id #{inspect(id)} in `include` (the last part of its URL)"}
    end
  end

  defp drive_include(_), do: {:error, "`include` must be a list of shared drive or folder ids"}

  # "root" is an alias for the account's own drive, which no file is ever below:
  # that is `my_drive`.
  defp drive_id?(id), do: is_binary(id) and id != "root" and Regex.match?(@drive_id_format, id)

  # No key without filters, as in a config from before there were any.
  defp label_config([]), do: %{}
  defp label_config(filters), do: %{"include_labels" => filters}

  defp label_filters(tables) when is_list(tables) do
    with {:ok, filters} <- map_while(tables, &label_filter/1) do
      case filters -- Enum.uniq_by(filters, &String.downcase(&1["label"])) do
        [] -> {:ok, Enum.sort(filters)}
        [twice | _] -> {:error, "two `include_labels` for #{inspect(twice["label"])}"}
      end
    end
  end

  defp label_filters(_),
    do: {:error, "`include_labels` must be an array of tables ([[drive.include_labels]])"}

  defp label_filter(%{"label" => label} = table) when is_binary(label) do
    values = Map.get(table, "values", [])
    unlabeled = Map.get(table, "unlabeled", false)
    unknown = Map.keys(table) -- ~w(label values unlabeled)

    problem =
      cond do
        unknown != [] -> "unknown key(s) #{Enum.join(unknown, ", ")}"
        String.trim(label) == "" -> "`label` is empty"
        not names?(values) -> "`values` must be a list of the label's choices"
        not is_boolean(unlabeled) -> "`unlabeled` must be true or false"
        values == [] and not unlabeled -> "no Doc can pass without `values` or `unlabeled = true`"
        true -> nil
      end

    if problem,
      do: {:error, "include_labels #{inspect(label)}: #{problem}"},
      else:
        {:ok,
         %{
           "label" => String.trim(label),
           "values" => values |> Enum.uniq() |> Enum.sort(),
           "unlabeled" => unlabeled
         }}
  end

  defp label_filter(_), do: {:error, "include_labels: `label` is a required string"}

  defp names?(values),
    do: is_list(values) and Enum.all?(values, &(is_binary(&1) and String.trim(&1) != ""))

  # The checks every table shares: no unknown keys, a boolean `active`.
  defp build(item, keys, source_type, identifier, name) do
    active = Map.get(item, "active", true)
    unknown = Map.keys(item) -- ["active" | keys]

    cond do
      unknown != [] ->
        {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}

      not is_boolean(active) ->
        {:error, "`active` must be true or false"}

      not (storable?(identifier) and storable?(name)) ->
        {:error, "longer than 255 characters, or with a control character"}

      true ->
        {:ok, %{source_type: source_type, identifier: identifier, name: name, active: active}}
    end
  end

  # In the columns they are for.
  defp storable?(text),
    do: String.length(text) <= 255 and not String.match?(text, ~r/[[:cntrl:]]/)

  defp names(entries, url),
    do: Enum.map_join(for(e <- entries, e.identifier == url, do: e.name), ", ", &inspect/1)

  defp unique(entries, key, label) do
    case entries
         |> Enum.frequencies_by(&Map.fetch!(&1, key))
         |> Enum.find(fn {_, n} -> n > 1 end) do
      nil -> :ok
      # Not quoted: a password in it can't always be told apart.
      {url, _} when label == "url" -> {:error, "duplicate url of #{names(entries, url)}"}
      {value, _} -> {:error, "duplicate #{label} #{inspect(value)}"}
    end
  end
end
