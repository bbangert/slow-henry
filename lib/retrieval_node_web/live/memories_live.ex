defmodule RetrievalNodeWeb.MemoriesLive do
  @moduledoc """
  Read-only audit view of the agent-memory store: every memory newest first,
  including superseded rows and tombstones. Filters live in the URL.
  """
  use RetrievalNodeWeb, :live_view

  alias RetrievalNode.Memory.Browse
  alias RetrievalNodeWeb.Format

  @clip 240

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Memories", boards: Browse.boards(), scopes: Browse.scopes())
     |> stream(:memories, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = Browse.normalize(params)

    {:noreply,
     socket
     |> assign(filters: filters, form: to_form(form_params(filters)))
     |> load(filters, reset: true)}
  end

  @impl true
  def handle_event("filter", params, socket) do
    {:noreply, push_patch(socket, to: ~p"/memories?#{query(params)}")}
  end

  def handle_event("more", _params, %{assigns: %{next: next}} = socket) when is_integer(next) do
    {:noreply, load(socket, %{socket.assigns.filters | cursor: next}, reset: false)}
  end

  def handle_event("more", _params, socket), do: {:noreply, socket}

  defp load(socket, filters, reset: reset) do
    {rows, next} = Browse.list(filters)

    socket
    |> stream(:memories, rows, reset: reset)
    |> assign(next: next)
    |> then(fn socket ->
      if reset, do: assign(socket, empty?: rows == []), else: socket
    end)
  end

  defp form_params(filters) do
    %{
      "q" => filters.q,
      "board" => filters.board,
      "scope" => filters.scope,
      "hide" => to_string(filters.hide_dead)
    }
  end

  # Only the validated filters reach the URL; the cursor is not part of a
  # filter change.
  defp query(params) do
    filters = Browse.normalize(params)

    [q: filters.q, board: filters.board, scope: filters.scope]
    |> Enum.reject(fn {_k, v} -> v == "" end)
    |> then(&if filters.hide_dead, do: &1 ++ [hide: "true"], else: &1)
  end

  # The option lists are capped and loaded at mount, so a linked filter value
  # may be missing from them; without it the select would show "All" and the
  # next form change would drop the filter.
  defp with_active(options, ""), do: options
  defp with_active(options, value), do: if(value in options, do: options, else: [value | options])

  defp short_board(board), do: String.slice(board, -4, 4)

  # A tombstone's refs is `[forgotten_id]`.
  defp hidden_id(%{kind: "tombstone", refs: [id | _]}) when is_integer(id), do: id
  defp hidden_id(_), do: nil

  defp clip, do: @clip
  defp long?(text), do: String.length(text) > @clip

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:memories}>
      <.form
        for={@form}
        id="memories-form"
        phx-change="filter"
        phx-submit="filter"
        class="grid items-end gap-2 sm:grid-cols-[minmax(0,1fr)_12rem_12rem_auto]"
      >
        <.input
          field={@form[:q]}
          type="search"
          label="Keyword"
          placeholder="Search memories…"
          autocomplete="off"
          phx-debounce="300"
        />
        <.input
          field={@form[:board]}
          type="select"
          label="Board"
          options={[{"All boards", ""} | with_active(@boards, @filters.board)]}
        />
        <.input
          field={@form[:scope]}
          type="select"
          label="Scope"
          options={[{"All scopes", ""} | with_active(@scopes, @filters.scope)]}
        />
        <.input field={@form[:hide]} type="checkbox" label="Hide superseded and forgotten" />
      </.form>

      <p :if={@empty?} id="memories-empty" class="opacity-60">
        No memories match.
      </p>

      <div :if={!@empty?} class="overflow-x-auto rounded-box border border-base-300">
        <table id="memories-table" class="table table-sm">
          <thead>
            <tr>
              <th>Id</th>
              <th>Kind</th>
              <th>Scope</th>
              <th>Text</th>
              <th>Created</th>
              <th>Task</th>
              <th>Board</th>
              <th>Vector</th>
            </tr>
          </thead>
          <tbody id="memories" phx-update="stream">
            <tr
              :for={{dom_id, m} <- @streams.memories}
              id={dom_id}
              class={["align-top hover:bg-base-200", m.superseded_by && "opacity-60"]}
            >
              <td class="tabular-nums">{m.id}</td>
              <td>
                <span class="badge badge-ghost badge-sm">{m.kind}</span>
                <div :if={hidden_id(m)} id={"hides-#{m.id}"} class="badge badge-warning badge-sm mt-1">
                  forget record, hides #{hidden_id(m)}
                </div>
                <div
                  :if={m.superseded_by}
                  id={"superseded-#{m.id}"}
                  class="badge badge-neutral badge-sm mt-1"
                >
                  superseded by #{m.superseded_by}
                </div>
              </td>
              <td>{m.scope}</td>
              <td class="max-w-md whitespace-pre-wrap break-words">
                <details :if={long?(m.text)} id={"text-#{m.id}"}>
                  <summary class="cursor-pointer">{Format.truncate(m.text, clip())}</summary>
                  {m.text}
                </details>
                <span :if={!long?(m.text)}>{m.text}</span>
              </td>
              <td class="whitespace-nowrap" title={DateTime.to_iso8601(m.created_at)}>
                {Format.ago(m.created_at)}
              </td>
              <td>{m.source_task}</td>
              <td class="font-mono text-xs" title={m.board}>{short_board(m.board)}</td>
              <td>
                <span :if={m.embedded} id={"embedded-#{m.id}"} title="embedded">
                  <.icon name="hero-check-circle" class="size-4 text-success" />
                </span>
                <span :if={!m.embedded} id={"pending-#{m.id}"} class="text-xs opacity-60">
                  pending
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div :if={@next} class="text-center">
        <button id="load-more" type="button" phx-click="more" class="btn btn-sm">
          Load older memories
        </button>
      </div>
    </Layouts.app>
    """
  end
end
