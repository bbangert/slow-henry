defmodule RetrievalNode.SourcesFile.Editor do
  @moduledoc """
  Reads `sources.toml` for a page that edits it, and writes what came of that. Only
  `SourcesFile.Watcher` calls `save/3`: in the server it is the one process that writes
  and applies the file.

  ## What a page gets to see and to ask for

  A clone url can hold a password, so the page gets the git sources with their url
  masked. Both ways the file is a **document**: the map that `SourcesFile.parse/1`
  takes, in which a source that is already there has `"keep" => position`. Its url is
  then put back from the file, whatever the page says it is.

  The page has no login, so a new url is held to more than in the file: `https://` only,
  since `file://` would index a repository of the server's own disk, and without a user
  or password.

  A document is for one version of the file, whose hash comes with it. When the file was
  changed since, nothing is written: the positions would be wrong, and the other change
  would be lost.

  ## The file

  Written anew from the sources, without the comments it had. The new file is complete
  and validated before it replaces the old one, whose permissions it gets. A symbolic
  link is not replaced, since that would leave the file behind it as it was.
  """

  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile

  @header """
  # The sources indexed by Slow Henry, written by its page "Edit sources", which
  # doesn't keep comments. It can also be edited by hand: see sources.example.toml.
  """
  @new_mode 0o600

  @typedoc "The hash of a version of the file, nil for no file."
  @type version :: binary() | nil
  @type document :: %{optional(String.t()) => term()}

  @doc """
  The file as a document without passwords, and its version. Every git source has its
  url, masked, besides `"keep"`. A file that isn't there is one without sources.
  """
  @spec load(Path.t()) :: {:ok, document(), version()} | {:error, String.t()}
  def load(path) do
    with {:ok, version, entries} <- current(path), do: {:ok, document(entries), version}
  end

  defp document(entries) do
    by_type = Enum.group_by(entries, & &1.source_type)

    git =
      for {e, position} <- Enum.with_index(by_type[:git_repo] || []) do
        url = Source.shown_identifier(e)
        common = %{"name" => e.name, "active" => e.active, "keep" => position, "url" => url}
        Map.merge(e.options, common)
      end

    jira =
      for e <- by_type[:jira_project] || [] do
        Map.merge(Map.from_keys(e.fields, true), %{
          "project" => e.identifier,
          "active" => e.active
        })
      end

    drive =
      for e <- by_type[:drive_folder] || [],
          into: %{},
          do: {"drive", Map.put(e.config, "active", e.active)}

    Map.merge(%{"git" => git, "jira" => jira}, drive)
  end

  @doc "Whether a page may add a git source with `url`, and why not."
  @spec check_url(String.t()) :: :ok | {:error, String.t()}
  def check_url(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when host not in [nil, ""] ->
        :ok

      _ ->
        {:error,
         "A new repository needs an https:// URL without a user or password. " <>
           "Others can be added to the file by hand."}
    end
  end

  @doc "What saving `document` would do, a line for each source that changes."
  @spec preview(Path.t(), document(), version()) ::
          {:ok, [String.t()]} | {:error, :changed | String.t()}
  def preview(path, document, version) do
    with {:ok, entries, _body} <- build(path, document, version),
         {:ok, changes} <- SourcesFile.plan(entries),
         {:ok, _version, current} <- current(path) do
      lines =
        for change <- changes,
            not match?({:unchanged, _}, change),
            do: SourcesFile.describe_change(change)

      {:ok, lines ++ file_only(current, entries, lines)}
    end
  end

  # An inactive source that is taken out of the file stays what it is, and so do all of
  # them when the sources were changed in another way before the file.
  defp file_only(current, entries, lines) do
    listed = MapSet.new(entries, &{&1.source_type, &1.identifier})

    removed =
      for e <- current,
          not e.active,
          not MapSet.member?(listed, {e.source_type, e.identifier}),
          do: "not listed any more: #{e.name} (already inactive)"

    if lines == [] and removed == [] and current != entries,
      do: ["only the file: the sources are like this already"],
      else: removed
  end

  @doc "Replaces the file, and returns its content."
  @spec save(Path.t(), document(), version()) ::
          {:ok, String.t()} | {:error, :changed | String.t()}
  def save(path, document, version) do
    with {:ok, entries, body} <- build(path, document, version),
         # What can't be applied isn't worth saving.
         {:ok, _changes} <- SourcesFile.plan(entries),
         :ok <- write(path, body, version),
         do: {:ok, body}
  end

  defp build(path, document, version) do
    with {:ok, ^version, current} <- current(path),
         {:ok, document} <- with_urls(document, current),
         {:ok, entries} <- SourcesFile.parse(document),
         body = encode(entries),
         # The file says what was asked for.
         {:ok, ^entries} <- SourcesFile.decode(path, body),
         true <- SourcesFile.fits?(body) do
      {:ok, entries, body}
    else
      {:ok, _other_version, _entries} -> {:error, :changed}
      {:ok, _other_entries} -> {:error, "these sources can't be written to the file"}
      false -> {:error, "these sources are too many for the file"}
      {:error, :changed} -> {:error, :changed}
      {:error, message} -> {:error, Source.hide_password(message)}
    end
  end

  defp current(path) do
    with {:ok, body, version} <- read(path),
         {:ok, entries} <- if(version, do: SourcesFile.decode(path, body), else: {:ok, []}),
         do: {:ok, version, entries}
  end

  defp read(path) do
    if File.lstat(path) == {:error, :enoent} do
      {:ok, "", nil}
    else
      with {:ok, body} <- SourcesFile.read(path),
           do: {:ok, body, :crypto.hash(:sha256, body)}
    end
  end

  defp with_urls(document, current) do
    urls = for %{source_type: :git_repo, identifier: url} <- current, do: url

    document
    |> Map.get("git", [])
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, items} ->
      case with_url(item, urls) do
        {:ok, item} -> {:cont, {:ok, [item | items]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Map.put(document, "git", Enum.reverse(items))}
      error -> error
    end
  end

  defp with_url(%{"keep" => position} = item, urls) when is_integer(position) and position >= 0 do
    case Enum.at(urls, position) do
      nil -> {:error, :changed}
      url -> {:ok, item |> Map.delete("keep") |> Map.put("url", url)}
    end
  end

  defp with_url(%{"url" => url} = item, _urls) when is_binary(url),
    do: with(:ok <- check_url(url), do: {:ok, item})

  defp with_url(_item, _urls), do: {:error, "A repository needs a URL."}

  ## The file's text

  @doc "The file with `entries`, as `SourcesFile.parse/1` returns them."
  @spec encode([SourcesFile.entry()]) :: String.t()
  def encode(entries), do: Enum.map_join([@header | Enum.map(entries, &table/1)], "\n", & &1)

  defp table(%{source_type: :git_repo} = e) do
    options = for key <- SourcesFile.git_options(), value = e.options[key], do: {key, value}
    lines("[[git]]", [{"name", e.name}, {"url", e.identifier}] ++ active(e) ++ options)
  end

  defp table(%{source_type: :jira_project} = e) do
    fields = for field <- e.fields, do: {field, true}
    lines("[[jira]]", [{"project", e.identifier}] ++ active(e) ++ fields)
  end

  defp table(%{source_type: :drive_folder, config: config} = e) do
    {filters, scope} = Map.pop(config, "include_labels", [])
    scope = for key <- ~w(my_drive shared_with_me include), do: {key, scope[key]}

    tables =
      for filter <- filters do
        pairs = for key <- ~w(label values unlabeled), do: {key, filter[key]}
        "\n" <> lines("[[drive.include_labels]]", pairs)
      end

    lines("[drive]", scope ++ active(e)) <> Enum.join(tables)
  end

  defp active(%{active: true}), do: []
  defp active(%{active: false}), do: [{"active", false}]

  defp lines(heading, pairs) do
    Enum.map_join([heading | Enum.map(pairs, &pair/1)], &(&1 <> "\n"))
  end

  defp pair({key, value}), do: "#{key} = #{value(value)}"

  defp value(value) when is_boolean(value), do: to_string(value)
  defp value(values) when is_list(values), do: "[" <> Enum.map_join(values, ", ", &value/1) <> "]"
  # A JSON string is a TOML one, except that TOML also wants DEL escaped.
  defp value(text) when is_binary(text),
    do: text |> Jason.encode!() |> String.replace("\d", "\\u007F")

  ## Writing

  # sobelow: `path` is the operator's SOURCES_FILE, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(path, body, version) do
    new = path <> ".new"

    with {:ok, mode} <- mode(path),
         # What an interrupted write left behind.
         :ok <- remove(new),
         :ok <- File.write(new, "", [:exclusive]),
         # Before it has any content.
         :ok <- File.chmod(new, mode),
         :ok <- File.write(new, body, [:sync]),
         # Again, as the database was asked in between, which can take a while.
         {:ok, _body, ^version} <- read(path),
         :ok <- File.rename(new, path) do
      :ok
    else
      {:ok, _body, _other_version} ->
        _ = remove(new)
        {:error, :changed}

      {:error, message} when is_binary(message) ->
        _ = remove(new)
        {:error, message}

      {:error, reason} ->
        _ = remove(new)
        {:error, "#{path} can't be written: #{explain(reason)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp mode(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, mode: mode}} -> {:ok, Bitwise.band(mode, 0o777)}
      {:ok, _other} -> {:error, :not_regular}
      {:error, :enoent} -> {:ok, @new_mode}
      error -> error
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp explain(:not_regular), do: "it is a link or something else than a file"

  # Docker's mount of a single file can't be replaced.
  defp explain(:ebusy), do: "it is mounted by itself; mount its directory instead"

  defp explain(reason) when reason in [:erofs, :eacces, :eperm],
    do: "the server may only read it, or its directory (#{reason})"

  defp explain(reason), do: to_string(:file.format_error(reason))
end
