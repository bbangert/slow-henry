defmodule RetrievalNode.Ingest.DrivePolicy do
  @moduledoc """
  Which Drive files are indexed: live Google Docs that are in **scope**, as
  declared by `[drive]` in `sources.toml` (`RetrievalNode.SourcesFile`) and kept
  in the source's `config`:

    * `my_drive`: Docs the account owns;
    * `shared_with_me`: Docs someone shared directly with it. Drive doesn't mark
      the contents of a shared folder that way: list the folder in `include`;
    * `include`: everything in a shared drive, or below a folder, by id.

  Pure, except that finding a folder above a file takes lookups, done through
  the function the caller passes in.
  """

  alias RetrievalNode.Ingest.Drive

  @type scope :: %{String.t() => boolean() | [String.t()]}
  @typedoc "Folder id => the ids of its parents, as far as they are known."
  @type parents :: %{String.t() => [String.t()]}

  @doc """
  The scope in a Drive source's config, or `nil` when it has none: a source
  from before `[drive]` that `sources.toml` hasn't taken over yet. Two configs
  that index the same give equal scopes.
  """
  @spec scope(map() | nil) :: scope() | nil
  def scope(%{"my_drive" => my_drive} = config) do
    %{
      "my_drive" => my_drive,
      "shared_with_me" => Map.get(config, "shared_with_me", false),
      "include" => config |> Map.get("include", []) |> Enum.sort()
    }
  end

  def scope(_config), do: nil

  @doc """
  Whether `file` is to be indexed. `parents` is what earlier calls learned (start
  with `%{}`) and comes back extended; `fetch` gets a folder id and what is known
  by then, and returns `{:ok, parent_ids}`. Anything else it returns ends the
  search, which can be taken up again from the `parents` in `{:stop, _, parents}`.
  """
  @spec indexable(Drive.file(), scope(), parents(), fetch) ::
          {:ok, boolean(), parents()} | {:stop, term(), parents()}
        when fetch: (String.t(), parents() -> {:ok, [String.t()]} | term())
  def indexable(file, scope, parents, fetch) do
    cond do
      not Drive.live_doc?(file) -> {:ok, false, parents}
      scope["my_drive"] and file.owned_by_me -> {:ok, true, parents}
      scope["shared_with_me"] and file.shared_with_me -> {:ok, true, parents}
      file.drive_id in scope["include"] -> {:ok, true, parents}
      scope["include"] == [] -> {:ok, false, parents}
      true -> below(file.parents, scope["include"], [file.drive_id], parents, fetch)
    end
  end

  # Climbs from `ids` until it meets an included folder or runs out of parents.
  # `seen` makes it end even if Drive ever answered with a loop, and starts with
  # the shared drive, whose id is also its top folder's.
  defp below([], _include, _seen, parents, _fetch), do: {:ok, false, parents}

  defp below([id | rest], include, seen, parents, fetch) do
    cond do
      id in include ->
        {:ok, true, parents}

      id in seen ->
        below(rest, include, seen, parents, fetch)

      true ->
        case parents_of(id, parents, fetch) do
          {:ok, above} ->
            below(above ++ rest, include, [id | seen], Map.put(parents, id, above), fetch)

          stop ->
            {:stop, stop, parents}
        end
    end
  end

  defp parents_of(id, parents, fetch) do
    case parents do
      %{^id => above} -> {:ok, above}
      _ -> fetch.(id, parents)
    end
  end
end
