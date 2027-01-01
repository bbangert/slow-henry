defmodule RetrievalNode.Ingest.GitHubDocs do
  @moduledoc """
  Documents of a git source that are not files of its repository: what GitHub
  holds beside the code (today pull requests, `Workers.PullRequestSync`).

  Each has a **virtual path**, `.git/<kind>/<id>` (`.git/pulls/12`). Git refuses a
  tree entry named `.git`, so no file of the repository can have the same one.
  `RepoSync` leaves every virtual path alone, and `exclude` doesn't apply to them.

  `pull/3` walks a GitHub listing and stages its rows; like every sync it never
  touches `chunks`, which only `SourceOwner` writes.

  ## The cursor

  Each kind has its own key in the source's cursor (`SyncCursor`):

    * `watermark`: the latest update seen by the last complete pass.
    * `pass`, while one is unfinished: the cursor of the next page (`after`), the
      update it stops at (`until`, nil for everything), the latest update it saw
      (`newest`), and `force` when it re-chunks.

  A listing is read from the latest update back to `until`, and the watermark moves
  only when a pass is complete. An item updated while a pass is running moves to
  the front, where the next pass finds it, so none is missed however many there
  are or how many share a time.
  """

  import Ecto.Query

  alias RetrievalNode.Chunking
  alias RetrievalNode.Ingest.{PendingChunks, SourceOwner, SyncCursor}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @root ".git/"
  # Bounds one run, which holds one of the few sync slots.
  @max_pages 20
  # A pass starts this long before the watermark, for an update that GitHub's
  # listing didn't show yet. The owner skips what didn't change.
  @overlap_s 300

  @type item :: %{required(:updated_at) => String.t(), optional(atom()) => term()}
  @type listing :: %{
          key: String.t(),
          page: (String.t() | nil -> {:ok, [item()], String.t() | nil} | term()),
          row: (item() -> map())
        }

  @doc "The virtual path of a document."
  @spec path(String.t(), term()) :: String.t()
  def path(kind, id), do: "#{@root}#{kind}/#{id}"

  @doc "Whether `path` is virtual, rather than that of a file of the repository."
  @spec virtual?(String.t() | nil) :: boolean()
  def virtual?(path), do: is_binary(path) and String.starts_with?(path, @root)

  @doc """
  Makes the next pass read everything again and stage it with `force: true`, in
  place of an unfinished one.
  """
  @spec restart!(Source.t(), String.t()) :: :ok
  def restart!(source, key) do
    cursor = SyncCursor.get(source.id, key) || %{}
    SyncCursor.put!(source.id, %{key => Map.put(cursor, "pass", %{"force" => true})})
  end

  @doc """
  Continues the pass over a listing, or starts one. Stages a page's rows and saves
  the cursor in one transaction. `{:snooze, seconds}` after #{@max_pages} pages when
  more remain, or whatever stopped `listing.page`.
  """
  @spec pull(Source.t(), listing()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def pull(source, listing) do
    cursor = SyncCursor.get(source.id, listing.key) || %{}
    pull(source, listing, Map.put_new(cursor, "pass", new_pass(cursor)), 1)
  end

  defp new_pass(%{"watermark" => watermark}) when is_binary(watermark) do
    {:ok, at, _offset} = DateTime.from_iso8601(watermark)
    %{"until" => at |> DateTime.add(-@overlap_s) |> DateTime.to_iso8601()}
  end

  defp new_pass(_cursor), do: %{}

  defp pull(source, listing, %{"pass" => pass} = cursor, page) do
    case listing.page.(pass["after"]) do
      {:ok, items, next} ->
        {new, seen} = Enum.split_while(items, &newer?(&1, pass["until"]))
        cursor = advance(cursor, items, if(seen == [], do: next))
        force? = pass["force"] == true
        stage!(source, listing, Enum.map(new, &Map.put(listing.row.(&1), :force, force?)), cursor)

        cond do
          not is_map_key(cursor, "pass") -> :ok
          page >= @max_pages -> {:snooze, 1}
          true -> pull(source, listing, cursor, page + 1)
        end

      # The pass starts over, or every retry would fail on the same cursor.
      {:error, :invalid_cursor} = error ->
        pass = Map.drop(pass, ["after", "newest"])
        SyncCursor.put!(source.id, %{listing.key => %{cursor | "pass" => pass}})
        error

      stop ->
        stop
    end
  end

  defp newer?(_item, nil), do: true
  # ISO 8601 in UTC, to the second: they sort as text.
  defp newer?(item, until), do: item.updated_at >= until

  defp advance(%{"pass" => pass} = cursor, items, next) do
    newest = pass["newest"] || items |> List.first(%{}) |> Map.get(:updated_at)

    if next,
      do: %{cursor | "pass" => Map.merge(pass, %{"after" => next, "newest" => newest})},
      else: %{"watermark" => newest || cursor["watermark"]}
  end

  defp stage!(source, listing, rows, cursor) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          SyncCursor.put!(source.id, %{listing.key => cursor})
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
  end

  @doc """
  The row for a document: `text` is markdown, and `metadata` must hold no free text
  (it is not scrubbed), with a `name` to show. A change of either replaces the
  document.
  """
  @spec row(Source.t(), String.t(), String.t(), map()) :: map()
  def row(source, path, text, %{"name" => _} = metadata) do
    if Chunking.binary_content?(text) do
      deletion_row(source, path)
    else
      source
      |> identity(path, metadata)
      |> Map.merge(%{
        lang: "markdown",
        content_hash: sha256([text, Jason.encode!(metadata)]),
        raw_content: text
      })
    end
  end

  defp deletion_row(source, path),
    do: source |> identity(path, %{}) |> Map.put(:status, "deleted")

  defp identity(source, path, metadata) do
    %{
      source: "git",
      source_id: source.id,
      source_type: "git_repo",
      repo: Source.mirror_slug(source),
      natural_key: "repo:#{source.id}:#{path}",
      metadata: Map.put(metadata, "path", path)
    }
  end

  @doc """
  Stages the deletion of every document of `kind`, indexed or staged, and removes
  its `key` from the cursor: turned on again, everything is read again.
  """
  @spec purge!(Source.t(), String.t(), String.t()) :: :ok
  def purge!(source, kind, key) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          rows = source |> paths(path(kind, "")) |> Enum.map(&deletion_row(source, &1))
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          SyncCursor.delete!(source.id, key)
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
    :ok
  end

  # One statement, so the owner moving a row from staged to indexed can't hide it.
  defp paths(source, prefix) do
    chunks =
      from c in Chunk,
        where: c.source_id == ^source.id,
        where: fragment("starts_with(?->>'path', ?)", c.metadata, ^prefix),
        select: fragment("?->>'path'", c.metadata)

    staged =
      from p in PendingChunk,
        where: p.source_id == ^source.id and p.status == "raw",
        where: fragment("starts_with(?->>'path', ?)", p.metadata, ^prefix),
        select: fragment("?->>'path'", p.metadata)

    chunks |> union(^staged) |> Repo.all()
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
