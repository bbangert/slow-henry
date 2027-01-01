defmodule RetrievalNode.Ingest.GitHubDocs do
  @moduledoc """
  Documents of a git source that are not files of its repository: what GitHub
  holds beside the code (pull requests, issues and releases, `Ingest.GitHubSync`).

  Each has a **virtual path**, `.git/<kind>/<id>` (`.git/pulls/12`). Git doesn't
  check out a path under `.git`, and `RepoSync` ignores one in a repository, so no
  file can take the place of a document. `exclude` doesn't apply to them.

  ## The cursor

  Each kind has its own key in the source's cursor (`SyncCursor`):

    * `scope`: the options of the source that decide which items are indexed, as they
      were at the last run. When they let in more, everything is read again; what they
      no longer let in is removed by every run.
    * `watermark`: the latest update seen by the last complete pass.
    * `pass`, while one is unfinished: the cursor of the next page (`after`), the
      update it stops at (`until`, nil for everything), and the latest update it saw
      (`newest`).
    * `rechunk`, while everything is staged again with `force: true`: the cursor of
      the next page (`after`). It reads the items in the order they were created, and
      comes before the pass.

  `ReleaseSync` has no scope or watermark, and the `after` of its `pass` and `rechunk` is
  a release's id.

  In a pass a listing is read from the latest update back to `until`, and the watermark moves
  only when a pass is complete. An item updated while a pass is running moves to
  the front, where the next pass finds it, so none is missed however many there
  are or how many share a time. A re-chunk can't rely on that: if the update left the
  text as it was, the owner would skip the item. Hence the other order, in which no
  update moves anything.
  """

  import Ecto.Query

  alias RetrievalNode.Ingest.{MaxAge, PendingChunks, SourceOwner, SyncCursor}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, PendingChunk, Source}

  @root ".git/"
  # Bounds one run, which holds one of the few sync slots.
  @max_pages 60
  # A pass starts this long before the watermark, for an update that GitHub's
  # listing didn't show yet. The owner skips what didn't change.
  @overlap_s 300

  @type item :: %{required(:updated_at) => String.t(), optional(atom()) => term()}
  @typedoc """
  What `pull/2` walks: the documents of `kind`, whose cursor is under `key`. `scope`
  holds the options that are set, `outside` tells which documents they leave out (see
  `docs/2` for the fields). `page` lists items, `rows` makes the rows to stage of them.
  """
  @type listing :: %{
          kind: String.t(),
          key: String.t(),
          scope: %{String.t() => term()},
          outside: Ecto.Query.dynamic_expr(),
          page: (:updated | :created, String.t() | nil ->
                   {:ok, [item()], String.t() | nil} | term()),
          rows: ([item()] -> {:ok, [map()]} | term())
        }

  @doc "The virtual path of a document. `id` is a number."
  @spec path(String.t(), non_neg_integer()) :: String.t()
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
  Removes what is out of scope, then continues where the cursor says, a re-chunk
  first, then a pass. Stages a page's rows and saves the cursor in one transaction.
  `{:snooze, seconds}` after #{@max_pages} pages when more remain, or whatever stopped
  `listing`.
  """
  @spec pull(Source.t(), listing()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def pull(source, listing) do
    cursor = rescope(SyncCursor.get(source.id, listing.key) || %{}, listing.scope)
    outside = source |> docs(under(listing.kind)) |> where(^listing.outside) |> paths()
    remove!(source, listing.key, outside, cursor)
    pull(source, listing, cursor, 1)
  end

  defp pull(_source, _listing, _cursor, page) when page > @max_pages, do: {:snooze, 1}

  defp pull(source, listing, %{"rechunk" => %{"after" => at}} = cursor, page) do
    with {:ok, items, next} <- listing.page.(:created, at),
         {:ok, rows} <- listing.rows.(items) do
      cursor =
        if next,
          do: %{cursor | "rechunk" => %{"after" => next}},
          else: Map.delete(cursor, "rechunk")

      stage!(source, listing.key, Enum.map(rows, &Map.put(&1, :force, true)), cursor)
      pull(source, listing, cursor, page + 1)
    else
      stop ->
        stopped(source, listing, restart(cursor), stop)
    end
  end

  defp pull(source, listing, cursor, page) do
    pass = cursor["pass"] || new_pass(cursor)

    with {:ok, items, next} <- listing.page.(:updated, pass["after"]),
         until = max(pass["until"] || "", MaxAge.cutoff(listing.scope)),
         # ISO 8601 in UTC, to the second: they sort as text.
         {new, seen} = Enum.split_while(items, &(&1.updated_at >= until)),
         {:ok, rows} <- listing.rows.(new) do
      cursor = advance(cursor, pass, items, if(seen == [], do: next))
      stage!(source, listing.key, rows, cursor)
      if cursor["pass"], do: pull(source, listing, cursor, page + 1), else: :ok
    else
      stop ->
        stopped(source, listing, restart(Map.put(cursor, "pass", pass)), stop)
    end
  end

  # The cursors of another scope's listing are of no use. With more let in, neither is
  # the watermark: what was left out may not have been updated since.
  defp rescope(cursor, scope) do
    old = cursor["scope"] || %{}

    cond do
      old == scope -> cursor
      wider?(old, scope) -> cursor |> Map.take(["rechunk"]) |> restart() |> put_scope(scope)
      true -> cursor |> restart() |> put_scope(scope)
    end
  end

  defp wider?(old, new) do
    Enum.any?(new, fn {option, value} -> value == true and old[option] != true end) or
      MaxAge.cutoff(new) < MaxAge.cutoff(old)
  end

  defp put_scope(cursor, scope) when scope == %{}, do: Map.delete(cursor, "scope")
  defp put_scope(cursor, scope), do: Map.put(cursor, "scope", scope)

  # Each listing from its first page, still back to where it had to go.
  defp restart(cursor) do
    Map.new(cursor, fn
      {"rechunk", _at} -> {"rechunk", %{"after" => nil}}
      {"pass", pass} -> {"pass", Map.drop(pass, ["after", "newest"])}
      other -> other
    end)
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

  defp advance(cursor, pass, items, next) do
    newest = pass["newest"] || items |> List.first(%{}) |> Map.get(:updated_at)

    if next,
      do: Map.put(cursor, "pass", Map.merge(pass, %{"after" => next, "newest" => newest})),
      else: cursor |> Map.delete("pass") |> Map.put("watermark", newest || cursor["watermark"])
  end

  @doc "Stages `rows` and saves the cursor of `key` in one transaction, then tells the owner."
  @spec stage!(Source.t(), String.t(), [map()], map()) :: :ok
  def stage!(source, key, rows, cursor) do
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          {:ok, _ids} = PendingChunks.insert_raw_all(rows)
          SyncCursor.put!(source.id, %{key => cursor})
        end,
        timeout: PendingChunks.insert_timeout()
      )

    SourceOwner.notify(source.id)
  end

  @doc """
  The row for the document `id` of `kind`: `text` is markdown, and `metadata` must hold no free text
  (it is not scrubbed), with a `name` to show. A change of either replaces the
  document.
  """
  @spec row(Source.t(), String.t(), pos_integer(), String.t(), map()) :: map()
  def row(source, kind, id, text, %{"name" => _} = metadata) do
    source
    |> identity(path(kind, id), metadata)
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
    case source |> docs(under(kind)) |> paths() do
      [] -> SyncCursor.delete!(source.id, key)
      paths -> remove!(source, key, paths, %{})
    end
  end

  @doc """
  Stages the deletion of the documents at `paths`, in batches, each of which counts even
  if a later one fails.
  """
  @spec remove!(Source.t(), String.t(), [String.t()], map()) :: :ok
  def remove!(source, key, paths, cursor) do
    for batch <- Enum.chunk_every(paths, 1000),
        do: stage!(source, key, Enum.map(batch, &deletion_row(source, &1)), cursor)

    :ok
  end

  @doc """
  Each document of `kind`, by path, with the `revision` in its metadata: that of the
  staged version, if any, also if the owner gave up on it. It would again. nil for one
  whose deletion is staged: to keep it, it must be staged again.
  """
  @spec revisions(Source.t(), String.t()) :: %{String.t() => String.t() | nil}
  def revisions(source, kind) do
    # First: one that the owner deletes before the next query is then just not found.
    newest = source |> newest(under(kind)) |> subquery()
    deleted = from p in newest, where: p.status == "deleted", select: p.metadata["path"]
    deleted = Map.new(Repo.all(deleted, timeout: PendingChunks.insert_timeout()), &{&1, nil})

    source
    |> docs(under(kind))
    |> distinct(true)
    |> order_by([d], d.staged)
    |> select([d], {d.path, d.revision, d.staged})
    |> Repo.all(timeout: PendingChunks.insert_timeout())
    |> Map.new(fn {path, revision, _staged} -> {path, Map.get(deleted, path, revision)} end)
  end

  @doc "The rows that delete those of the documents `ids` that there are."
  @spec deletions(Source.t(), String.t(), [term()]) :: [map()]
  def deletions(_source, _kind, []), do: []

  def deletions(source, kind, ids) do
    paths = Enum.map(ids, &path(kind, &1))
    there = dynamic([r], fragment("?->>'path'", r.metadata) in ^paths)
    source |> docs(there) |> paths() |> Enum.map(&deletion_row(source, &1))
  end

  defp paths(docs) do
    docs
    |> distinct(true)
    |> select([d], d.path)
    |> Repo.all(timeout: PendingChunks.insert_timeout())
  end

  @doc """
  Whether a row, by its `metadata`, is of a document of `kind`.

  The range is for the index on paths: a source may have a great many chunks of code.
  Ids are numbers, so it holds in any collation.
  """
  @spec under(String.t()) :: Ecto.Query.dynamic_expr()
  def under(kind) do
    dynamic(
      [r],
      fragment("starts_with(?->>'path', ?)", r.metadata, ^"#{@root}#{kind}/") and
        fragment(
          "?->>'path' BETWEEN ? AND ?",
          r.metadata,
          ^path(kind, 0),
          ^path(kind, 999_999_999_999)
        )
    )
  end

  # The documents that `match` takes, each as its newest version says: the staged one,
  # if any, since a pull request staged as merged may still be indexed as open. `dated`
  # is what its age counts from, "" if GitHub gave no date, as the workers have it. One
  # statement, so the owner moving a row from staged to indexed can't hide it. One with
  # a deletion staged counts as long as it is indexed, and so does one whose staged
  # version the owner gave up on, which has no content.
  defp docs(source, match) do
    newest = newest(source, match)

    staged =
      from p in subquery(newest),
        where: p.status == "raw",
        select: %{metadata: p.metadata, staged: true}

    staged_paths =
      from p in subquery(newest),
        where: p.status == "raw" and not is_nil(p.raw_content),
        select: fragment("?->>'path'", p.metadata)

    indexed =
      from c in Chunk,
        where: c.source_id == ^source.id,
        where: ^match,
        where: fragment("?->>'path'", c.metadata) not in subquery(staged_paths),
        select: %{metadata: c.metadata, staged: false}

    docs =
      from d in subquery(union_all(indexed, ^staged)),
        select: %{
          staged: d.staged,
          path: fragment("?->>'path'", d.metadata),
          state: fragment("?->>'state'", d.metadata),
          bot: fragment("jsonb_exists(?, 'bot')", d.metadata),
          revision: fragment("?->>'revision'", d.metadata),
          dated:
            fragment(
              "coalesce(?->>'updated_at', ?->>'merged_at', ?->>'closed_at', '')",
              d.metadata,
              d.metadata,
              d.metadata
            )
        }

    from(d in subquery(docs))
  end

  # The newest staged row of each document.
  defp newest(source, match) do
    from p in PendingChunk,
      where: p.source_id == ^source.id,
      where: ^match,
      distinct: p.natural_key,
      order_by: [asc: p.natural_key, desc: p.id]
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
