defmodule RetrievalNode.SourcesFile do
  @moduledoc """
  `sources.toml` is the source of truth for the git repos, Jira projects and
  Drive folders that are indexed. It is git-ignored (it names private repos);
  `sources.example.toml` is the template.

      [[git]]
      name = "adr"                                  # display name; sets the mirror slug at creation
      url = "https://github.com/my-org/adr.git"     # clone URL (the source identity)
      # active = false                              # keep indexed chunks, stop syncing
      # exclude = ["docs/*", "!docs/adr"]           # paths not to index (Ingest.PathFilter)
      # pull_requests = true                        # also index merged PRs (github.com; default false)

      [[jira]]
      project = "ENG"                               # project key (the source identity)
      # active = false
      # assignee = true                             # also index the assignee (default false)
      # reporter = true                             # also index the reporter (default false)
      # parent = true                               # also index the parent / epic (default false)

      [[drive]]
      folder = "0AbCdEf"                            # folder id (the source identity)
      # name = "handbook"                           # default "Drive: <folder>"
      # active = false

  Credentials are not in the file: see `Ingest.Jira` and `Ingest.Drive`. An
  entry without them is still registered; its syncs are cancelled with a
  warning naming the missing variables.

  **A Drive folder id does not restrict what is synced**: it is only the
  source's identity, and each `[[drive]]` source indexes every Google Doc its
  credentials see change. So declare one.

  A git `name` becomes the mirror directory and the `repo` slug on chunks (and in
  MCP `list_repos`) when the source is created. Renaming a source later only
  changes its display name: the original slug is pinned in
  `config["mirror_slug"]`. A new entry may not reuse any existing git source's
  slug (a changed url is a new source, so it needs a new name). The only parts
  of `config` managed from the file are a git source's options (`exclude`) and a
  Jira project's optional fields (`Ingest.Jira.optional_fields/0`).

  `apply/1` aligns the `sources` table with the file:

    * an entry with no matching source is **added** and gets its first sync;
    * a known one whose name, `active` flag, git options or optional Jira fields
      differ is **updated**; re-activation, or a change of options or fields,
      triggers a sync (which finds out what changed by itself, so one that was
      already running loses nothing: the next one does);
    * a source of a **managed type** that is in the database but no longer in
      the file is **deactivated** — never deleted, so its chunks stay
      searchable and putting it back resumes from its cursor.

  Git is always managed. Jira and Drive are each managed only while the file
  has at least one table of that type, so a file that never mentions them
  leaves sources registered by `mix rn.seed` alone. It follows that removing
  the last `[[jira]]` or `[[drive]]` table deactivates nothing: keep the table
  with `active = false` instead.
  """

  import Ecto.Query

  alias RetrievalNode.GitHub
  alias RetrievalNode.Ingest.{Jira, PathFilter}
  alias RetrievalNode.Inventory
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source

  # The `[[git]]` options kept in `config`. One left at its default has no key.
  @git_options ~w(exclude pull_requests)

  @default_path "sources.toml"
  @always_managed [:git_repo]
  # One optional leading dot (GitHub's org-profile repo is `.github`), then an
  # alphanumeric: `.`, `..`, `./x` and `../x` stay rejected. The name is also the
  # default mirror slug; GitMirror.mirror_path/1 adds Path.safe_relative/1.
  @name_format ~r/\A\.?[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @url_schemes ~w(https:// http:// ssh:// git:// file://)
  # Also keeps the key safe to interpolate into JQL.
  @project_format ~r/\A[A-Z][A-Z0-9_]*\z/
  @folder_format ~r/\A[A-Za-z0-9_-]+\z/
  # Section => what its identifier is called, for error messages.
  @sections [{"git", "url"}, {"jira", "project"}, {"drive", "folder"}]

  @typedoc "A source as the file wants it. Only a git entry has `options`, a Jira one `fields`."
  @type entry :: %{
          required(:source_type) => :git_repo | :jira_project | :drive_folder,
          required(:identifier) => String.t(),
          required(:name) => String.t(),
          required(:active) => boolean(),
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

  @doc "Reads and validates the file."
  @spec load(Path.t()) :: {:ok, [entry()]} | {:error, String.t()}
  def load(path) do
    with {:ok, body} <- read(path),
         {:ok, doc} <- decode(path, body) do
      parse(doc)
    end
  end

  @doc "Validates an already-decoded TOML document."
  @spec parse(map()) :: {:ok, [entry()]} | {:error, String.t()}
  def parse(doc) do
    with :ok <- known_sections(doc),
         {:ok, sections} <- map_while(@sections, &section(doc, &1)) do
      {:ok, Enum.concat(sections)}
    end
  end

  @doc """
  What `apply/1` would do, without writing anything. Errors when an added
  entry's name is already the mirror slug of an existing git source.
  """
  @spec plan([entry()]) :: {:ok, [change()]} | {:error, String.t()}
  def plan(entries) do
    managed = Enum.uniq(@always_managed ++ Enum.map(entries, & &1.source_type))
    existing = Repo.all(from s in Source, where: s.source_type in ^managed)
    by_key = Map.new(existing, &{{&1.source_type, &1.identifier}, &1})
    wanted = MapSet.new(entries, &{&1.source_type, &1.identifier})

    planned = Enum.map(entries, &plan_entry(&1, by_key))

    retired =
      for s <- existing,
          s.active,
          not MapSet.member?(wanted, {s.source_type, s.identifier}),
          do: {:deactivate, s}

    with :ok <- check_slugs(planned, existing) do
      {:ok, planned ++ retired}
    end
  end

  defp plan_entry(entry, by_key) do
    case Map.fetch(by_key, {entry.source_type, entry.identifier}) do
      :error -> {:add, entry}
      {:ok, s} -> if same?(s, entry), do: {:unchanged, s}, else: {:update, s, entry}
    end
  end

  defp same?(s, e), do: s.name == e.name and s.active == e.active and not config_changed?(s, e)

  defp config_changed?(s, %{fields: fields}), do: Jira.enabled_fields(s.config) != fields
  defp config_changed?(s, %{options: options}), do: git_options(s) != options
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
     "name #{inspect(e.name)} is already the mirror slug of #{s.identifier} " <>
       "(#{state}); a changed url is a new source, so give it a new name"}
  end

  @doc """
  Applies `plan/1` in one transaction. The sync job for every added or
  re-activated source is inserted (via `Inventory.enqueue_sync/1`) inside that
  same transaction, so a failed enqueue rolls the source writes back. A source
  with `policy: :deny` is written but not enqueued. Requires a running Oban instance.
  """
  @spec apply([entry()]) :: {:ok, [change()]} | {:error, term()}
  def apply(entries) do
    with {:ok, changes} <- plan(entries),
         {:ok, _} <- Repo.transaction(fn -> Enum.each(changes, &write_and_enqueue!/1) end) do
      {:ok, changes}
    end
  end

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
    |> Repo.insert()
  end

  defp write({:update, s, e}) do
    config = put_config(s.config || %{}, e)

    config =
      case pinned_slug(s, e) do
        nil -> config
        slug -> Map.put(config, "mirror_slug", slug)
      end

    s
    |> Source.update_changeset(%{name: e.name, active: e.active, config: config})
    |> Repo.update()
  end

  defp write({:deactivate, s}),
    do: s |> Source.update_changeset(%{active: false}) |> Repo.update()

  defp write({:unchanged, s}), do: {:ok, s}

  # Sets the config keys the file owns.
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
  def describe_change({:add, e}),
    do: "+ #{e.name} (#{e.identifier})#{if e.active, do: ", first sync", else: ", inactive"}"

  def describe_change({:update, s, e} = change) do
    diffs =
      [
        s.name != e.name && rename(s, e),
        s.active != e.active && "active #{s.active} -> #{e.active}",
        config_changed?(s, e) && config_diff(s, e),
        needs_sync?(change) && sync_note(s)
      ]
      |> Enum.filter(& &1)

    "~ #{e.name}: #{Enum.join(diffs, ", ")}"
  end

  def describe_change({:deactivate, s}),
    do: "- #{s.name}: not in file, deactivated (chunks kept)"

  def describe_change({:unchanged, s}), do: "= #{s.name}"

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
  defp read(path) do
    case File.read(path) do
      {:ok, body} ->
        {:ok, body}

      {:error, :enoent} ->
        {:error, "cannot read #{path}: no such file (start from sources.example.toml)"}

      {:error, reason} ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode(path, body) do
    case Toml.decode(body) do
      {:ok, doc} -> {:ok, doc}
      {:error, {:invalid_toml, reason}} -> {:error, "#{path}: #{reason}"}
      {:error, reason} -> {:error, "#{path}: #{inspect(reason)}"}
    end
  end

  defp known_sections(doc) do
    case Map.keys(doc) -- Enum.map(@sections, &elem(&1, 0)) do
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

  defp entry("git", %{"name" => name, "url" => url} = item)
       when is_binary(name) and is_binary(url) do
    cond do
      not Regex.match?(@name_format, name) ->
        {:error, "invalid name #{inspect(name)}"}

      not Enum.any?(@url_schemes, &String.starts_with?(url, &1)) ->
        {:error, "invalid url #{inspect(url)}"}

      not PathFilter.valid?(Map.get(item, "exclude", [])) ->
        {:error, "`exclude` must be a list of path patterns"}

      not is_boolean(Map.get(item, "pull_requests", false)) ->
        {:error, "`pull_requests` must be true or false"}

      item["pull_requests"] && is_nil(GitHub.repo(url)) ->
        {:error, "`pull_requests` needs a github.com url"}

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

  defp entry("drive", %{"folder" => folder} = item) when is_binary(folder) do
    name = Map.get(item, "name", "Drive: #{folder}")

    cond do
      not Regex.match?(@folder_format, folder) ->
        {:error, "invalid folder id #{inspect(folder)}"}

      not is_binary(name) or String.trim(name) == "" ->
        {:error, "`name` must be a non-empty string"}

      true ->
        build(item, ~w(folder name), :drive_folder, folder, name)
    end
  end

  defp entry("drive", _), do: {:error, "`folder` is a required string"}

  # The checks every table shares: no unknown keys, a boolean `active`.
  defp build(item, keys, source_type, identifier, name) do
    active = Map.get(item, "active", true)
    unknown = Map.keys(item) -- ["active" | keys]

    cond do
      unknown != [] ->
        {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}

      not is_boolean(active) ->
        {:error, "`active` must be true or false"}

      true ->
        {:ok, %{source_type: source_type, identifier: identifier, name: name, active: active}}
    end
  end

  defp unique(entries, key, label) do
    case entries
         |> Enum.frequencies_by(&Map.fetch!(&1, key))
         |> Enum.find(fn {_, n} -> n > 1 end) do
      nil -> :ok
      {value, _} -> {:error, "duplicate #{label} #{inspect(value)}"}
    end
  end
end
