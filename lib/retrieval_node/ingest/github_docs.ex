defmodule RetrievalNode.Ingest.GitHubDocs do
  @moduledoc """
  Documents of a git source that are not files of its repository: what GitHub
  holds beside the code (today pull requests, `Workers.PullRequestSync`).

  Each has a **virtual path**, `.git/<kind>/<id>` (`.git/pulls/12`). Git doesn't
  check out a path under `.git`, and `RepoSync` ignores one in a repository, so no
  file can take the place of a document. `exclude` doesn't apply to them.

  `pull/2` walks a GitHub listing and stages its rows; like every sync it never
  touches `chunks`, which only `SourceOwner` writes.

  ## The cursor

  Each kind has its own key in the source's cursor (`SyncCursor`):

    * `watermark`: the latest update seen by the last complete pass.
    * `pass`, while one is unfinished: the cursor of the next page (`after`), the
      update it stops at (`until`, nil for everything), and the latest update it saw
      (`newest`).
    * `rechunk`, while everything is staged again with `force: true`: the cursor of
      the next page (`after`). It reads the items in the order they were created, and
      comes before the pass.

  In a pass a listing is read from the latest update back to `until`, and the watermark moves
  only when a pass is complete. An item updated while a pass is running moves to
  the front, where the next pass finds it, so none is missed however many there
  are or how many share a time. A re-chunk can't rely on that: if the update left the
  text as it was, the owner would skip the item. Hence the other order, in which no
  update moves anything.
  """

  import Ecto.Query

  alias RetrievalNode.Ingest.{PendingChunks, SourceOwner, SyncCursor}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @root ".git/"
  # Bounds one run, which holds one of the few sync slots.
  @max_pages 60
  # A pass starts this long before the watermark, for an update that GitHub's
  # listing didn't show yet. The owner skips what didn't change.
  @overlap_s 300

  @type item :: %{required(:updated_at) => String.t(), optional(atom()) => term()}
  @type listing :: %{
          key: String.t(),
          page: (:updated | :created, String.t() | nil ->
                   {:ok, [item()], String.t() | nil} | term()),
          rows: ([item()] -> {:ok, [map()]} | term())
        }

  @doc "The virtual path of a document."
  @spec path(String.t(), term()) :: String.t()
  def path(kind, id), do: "#{@root}#{kind}/#{id}"

  @doc "Whether `path` is virtual, rather than that of a file of the repository."
  @spec virtual?(String.t() | nil) :: boolean()
  def virtual?(path), do: is_binary(path) and String.starts_with?(path, @root)

  @doc "Has `pull/2` stage everything again with `force: true`, from the beginning."
  @spec rechunk!(Source.t(), String.t()) :: :ok
  def rechunk!(source, key) do
    cursor = SyncCursor.get(source.id, key) || %{}
    SyncCursor.put!(source.id, %{key => Map.put(cursor, "rechunk", %{"after" => nil})})
  end

  @doc """
  Continues where the cursor says, a re-chunk first, then a pass. Stages a page's
  rows and saves the cursor in one transaction. `{:snooze, seconds}` after
  #{@max_pages} pages when more remain, or whatever stopped `listing`.
  """
  @spec pull(Source.t(), listing()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def pull(source, listing),
    do: pull(source, listing, SyncCursor.get(source.id, listing.key) || %{}, 1)

  defp pull(_source, _listing, _cursor, page) when page > @max_pages, do: {:snooze, 1}

  defp pull(source, listing, %{"rechunk" => %{"after" => at}} = cursor, page) do
    with {:ok, items, next} <- listing.page.(:created, at),
         {:ok, rows} <- listing.rows.(items) do
      cursor =
        if next,
          do: %{cursor | "rechunk" => %{"after" => next}},
          else: Map.delete(cursor, "rechunk")

      stage!(source, listing, Enum.map(rows, &Map.put(&1, :force, true)), cursor)
      pull(source, listing, cursor, page + 1)
    else
      stop ->
        stopped(source, listing, %{cursor | "rechunk" => %{"after" => nil}}, stop)
    end
  end

  defp pull(source, listing, cursor, page) do
    pass = cursor["pass"] || new_pass(cursor)

    with {:ok, items, next} <- listing.page.(:updated, pass["after"]),
         {new, seen} = Enum.split_while(items, &newer?(&1, pass["until"])),
         {:ok, rows} <- listing.rows.(new) do
      cursor = advance(cursor, pass, items, if(seen == [], do: next))
      stage!(source, listing, rows, cursor)
      if cursor["pass"], do: pull(source, listing, cursor, page + 1), else: :ok
    else
      stop ->
        over = Map.put(cursor, "pass", Map.drop(pass, ["after", "newest"]))
        stopped(source, listing, over, stop)
    end
  end

  # After a dead cursor, `start_over` is saved, or every retry would fail on it.
  defp stopped(source, listing, start_over, {:error, :invalid_cursor} = error) do
    SyncCursor.put!(source.id, %{listing.key => start_over})
    error
  end

  defp stopped(_source, _listing, _start_over, stop), do: stop

  defp new_pass(%{"watermark" => watermark}) when is_binary(watermark) do
    {:ok, at, _offset} = DateTime.from_iso8601(watermark)
    %{"until" => at |> DateTime.add(-@overlap_s) |> DateTime.to_iso8601()}
  end

  defp new_pass(_cursor), do: %{}

  defp newer?(_item, nil), do: true
  # ISO 8601 in UTC, to the second: they sort as text.
  defp newer?(item, until), do: item.updated_at >= until

  defp advance(cursor, pass, items, next) do
    newest = pass["newest"] || items |> List.first(%{}) |> Map.get(:updated_at)

    if next,
      do: Map.put(cursor, "pass", Map.merge(pass, %{"after" => next, "newest" => newest})),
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
    source
    |> identity(path, metadata)
    |> Map.merge(%{
      lang: "markdown",
      content_hash: sha256([text, Jason.encode!(metadata)]),
      raw_content: text
    })
  end

  # `force` passes to a newer row of the document: this one may replace a forced one.
  defp deletion_row(source, path),
    do: source |> identity(path, %{}) |> Map.merge(%{status: "deleted", force: true})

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
  Stages the deletion of every document of `kind`, indexed or staged, and empties
  its `key` in the cursor: turned on again, everything is read again. The key goes
  once no document is left, so a deletion the owner gave up on is staged again.
  """
  @spec purge!(Source.t(), String.t(), String.t()) :: :ok
  def purge!(source, kind, key) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          rows = source |> paths(path(kind, "")) |> Enum.map(&deletion_row(source, &1))
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)

          if rows == [],
            do: SyncCursor.delete!(source.id, key),
            else: SyncCursor.put!(source.id, %{key => %{}})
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
