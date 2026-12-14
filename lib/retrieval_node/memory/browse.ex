defmodule RetrievalNode.Memory.Browse do
  @moduledoc """
  Read-only listing of `memories` for the audit page. Unlike recall it shows
  superseded rows and tombstones too, newest first, paged by keyset on `id`.
  """
  import Ecto.Query

  alias RetrievalNode.Memory.Entry
  alias RetrievalNode.Repo

  @page_size 50
  @max_q 200
  @max_options 200

  @type filters :: %{
          q: String.t(),
          board: String.t(),
          scope: String.t(),
          hide_dead: boolean(),
          cursor: pos_integer() | nil
        }

  @doc "Rows per page."
  def page_size, do: @page_size

  @doc """
  Validates untrusted (URL) params into a filter map: unknown keys are dropped,
  strings are stripped of NUL bytes (which Postgres rejects), the keyword query
  is trimmed and capped, and a cursor that is not a positive integer is
  ignored. Board and scope are exact matches, so their whitespace is kept.
  """
  @spec normalize(map()) :: filters()
  def normalize(params) when is_map(params) do
    %{
      q: params |> text("q") |> String.slice(0, @max_q) |> String.trim(),
      board: text(params, "board"),
      scope: text(params, "scope"),
      hide_dead: params["hide"] == "true",
      cursor: cursor(params["cursor"])
    }
  end

  defp text(params, key) do
    case params[key] do
      value when is_binary(value) -> String.replace(value, "\0", "")
      _ -> ""
    end
  end

  defp cursor(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 and id <= 9_223_372_036_854_775_807 -> id
      _ -> nil
    end
  end

  defp cursor(_), do: nil

  @doc """
  One page of rows (maps, newest first) for `filters` (from `normalize/1`),
  starting below `filters.cursor`, and the cursor for the next page or `nil`
  when this was the last. The vector itself is never loaded, only `embedded`.
  """
  @spec list(filters()) :: {[map()], pos_integer() | nil}
  def list(filters) do
    rows =
      from(e in Entry,
        order_by: [desc: e.id],
        limit: ^(@page_size + 1),
        select: %{
          id: e.id,
          kind: e.kind,
          scope: e.scope,
          text: e.text,
          refs: e.refs,
          board: e.board,
          source_task: e.source_task,
          created_at: e.created_at,
          superseded_by: e.superseded_by,
          embedded: not is_nil(e.embedding)
        }
      )
      |> filter(filters)
      |> Repo.all()

    case Enum.split(rows, @page_size) do
      {page, []} -> {page, nil}
      {page, _more} -> {page, List.last(page).id}
    end
  end

  defp filter(query, filters) do
    query
    |> where_cursor(filters.cursor)
    |> where_match(filters.q)
    |> where_equal(:board, filters.board)
    |> where_equal(:scope, filters.scope)
    |> where_live(filters.hide_dead)
  end

  defp where_cursor(query, nil), do: query
  defp where_cursor(query, cursor), do: where(query, [e], e.id < ^cursor)

  defp where_match(query, ""), do: query

  defp where_match(query, q) do
    where(query, [e], fragment("? @@ websearch_to_tsquery('english', ?)", e.tsv, ^q))
  end

  defp where_equal(query, _field, ""), do: query
  defp where_equal(query, field, value), do: where(query, [e], field(e, ^field) == ^value)

  defp where_live(query, false), do: query

  defp where_live(query, true),
    do: where(query, [e], is_nil(e.superseded_by) and e.kind != "tombstone")

  @doc "Distinct boards, for the filter select."
  @spec boards() :: [String.t()]
  def boards do
    Repo.all(
      from e in Entry, distinct: true, order_by: e.board, limit: @max_options, select: e.board
    )
  end

  @doc "Distinct non-null scopes, for the filter select."
  @spec scopes() :: [String.t()]
  def scopes do
    Repo.all(
      from e in Entry,
        where: not is_nil(e.scope),
        distinct: true,
        order_by: e.scope,
        limit: @max_options,
        select: e.scope
    )
  end
end
