defmodule RetrievalNodeWeb.SourcesForm do
  @moduledoc """
  The fields of the "Edit sources" page: a document of `SourcesFile.Editor` as a list of
  rows, one for each source and one for each label filter of Google Drive, and back.

  A row is `%{key: id, kind: kind, item: table, lines: %{field => text}}`. `item` is the
  table in the document. `lines` is how its lists are edited, a value on each line.
  """

  # {the kind of a row, the fields that are} true or false, a text, or a list
  @fields %{
    git: %{
      booleans: ~w(active pull_requests open_pull_requests bot_pull_requests issues releases),
      texts: ~w(name max_age),
      lists: ~w(exclude)
    },
    jira: %{booleans: ~w(active assignee reporter parent), texts: [], lists: []},
    drive: %{booleans: ~w(active my_drive shared_with_me), texts: [], lists: ~w(include)},
    label: %{booleans: ~w(unlabeled), texts: ~w(label), lists: ~w(values)}
  }

  @type kind :: :git | :jira | :drive | :label
  @type row :: %{
          key: String.t(),
          kind: kind(),
          item: map(),
          lines: %{optional(String.t()) => String.t()}
        }

  @doc "The rows of a document."
  @spec rows(map()) :: [row()]
  def rows(document) do
    {labels, drive} =
      case document["drive"] do
        nil -> {[], []}
        drive -> {drive["include_labels"] || [], [Map.delete(drive, "include_labels")]}
      end

    for {kind, items} <- [
          git: document["git"],
          jira: document["jira"],
          drive: drive,
          label: labels
        ],
        {item, position} <- Enum.with_index(items),
        do: row("#{kind}-#{position}", kind, item)
  end

  @doc "A row for `item`. The keys `new-...` are for those that aren't in the file."
  @spec row(String.t(), kind(), map()) :: row()
  def row(key, kind, item) do
    lines = for field <- @fields[kind].lists, into: %{}, do: {field, join(item[field])}
    %{key: key, kind: kind, item: item, lines: lines}
  end

  defp join(nil), do: ""
  defp join(values), do: Enum.join(values, "\n")

  @doc "The document of the rows."
  @spec document([row()]) :: map()
  def document(rows) do
    items = fn kind -> for %{kind: ^kind, item: item} <- rows, do: item end
    git = for item <- items.(:git), do: Map.reject(item, &(&1 == {"max_age", ""}))
    sources = %{"git" => git, "jira" => items.(:jira)}

    case items.(:drive) do
      [] -> sources
      [drive] -> Map.put(sources, "drive", Map.put(drive, "include_labels", items.(:label)))
    end
  end

  @doc "Whether something was sent for just these rows."
  @spec same_rows?([row()], term()) :: boolean()
  def same_rows?(rows, sent) when is_map(sent),
    do: Enum.sort(Map.keys(sent)) == rows |> Enum.map(& &1.key) |> Enum.sort()

  def same_rows?(rows, _sent), do: rows == []

  @doc "The rows with what was sent for them, by key. Whatever else was sent is left out."
  @spec update([row()], term()) :: [row()]
  def update(rows, sent) when is_map(sent) do
    for row <- rows do
      case sent[row.key] do
        %{} = values -> update_row(row, values)
        _ -> row
      end
    end
  end

  def update(rows, _sent), do: rows

  defp update_row(row, values) do
    fields = @fields[row.kind]
    booleans = for field <- fields.booleans, into: %{}, do: {field, values[field] == "true"}
    texts = for field <- fields.texts, into: %{}, do: {field, text(values, field)}
    row = %{row | item: row.item |> Map.merge(booleans) |> Map.merge(texts)}
    Enum.reduce(fields.lists, row, &update_list(&2, &1, values))
  end

  # A list that wasn't touched stays as it is, with what a line can't show.
  defp update_list(row, field, values) do
    text = values |> text(field) |> sent_lines()

    if text == row.lines[field] |> String.trim() |> sent_lines() do
      row
    else
      list =
        for line <- String.split(text, "\n"),
            line = String.trim(line),
            line != "",
            do: value(field, line)

      %{row | item: Map.put(row.item, field, list), lines: Map.put(row.lines, field, text)}
    end
  end

  # Browsers have their own line breaks, also for one within a pattern.
  defp sent_lines(text), do: String.replace(text, ~r/\r\n?/, "\n")

  # The address of a folder or shared drive stands for its id.
  defp value("include", "https://drive.google.com/" <> path = url) do
    case Regex.run(~r{\bfolders/([A-Za-z0-9_-]+)}, path) do
      [_, id] -> id
      nil -> url
    end
  end

  defp value(_field, line), do: line

  @doc """
  Whether a row can be taken out. Not the last one of Jira or Drive that is in the file:
  without any, the file has no say about them, and they would go on syncing.
  """
  @spec removable?([row()], row()) :: boolean()
  def removable?(_rows, %{key: "new-" <> _number}), do: true

  def removable?(rows, %{kind: kind}) when kind in [:jira, :drive],
    do: Enum.count(rows, &(&1.kind == kind and not match?("new-" <> _number, &1.key))) > 1

  def removable?(_rows, _row), do: true

  @doc "The rows without one, and without the label filters when that is Drive."
  @spec remove([row()], row()) :: [row()]
  def remove(rows, %{kind: :drive}), do: Enum.reject(rows, &(&1.kind in [:drive, :label]))
  def remove(rows, %{key: key}), do: Enum.reject(rows, &(&1.key == key))

  @doc "A text that was sent, without the spaces around it; empty for anything else."
  @spec text(term(), String.t()) :: String.t()
  def text(%{} = params, name) do
    case params[name] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  def text(_params, _name), do: ""
end
