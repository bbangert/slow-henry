defmodule RetrievalNodeWeb.SourcesEditLive do
  @moduledoc """
  Edits the git sources in `sources.toml`. The others in the file stay as they are.

  What is edited is a document (`SourcesFile.Editor`), which holds no password. Nothing
  is written before the changes were shown: every edit takes the review away, and
  `SourcesFile.Watcher.save/2` validates the document again, refuses it when the file has
  changed since the page was loaded, and applies it.
  """
  use RetrievalNodeWeb, :live_view

  alias RetrievalNode.SourcesFile.{Editor, Watcher}
  alias RetrievalNodeWeb.SettingsAccess

  on_mount SettingsAccess

  @booleans [
    {"active", "Sync"},
    {"pull_requests", "Merged pull requests"},
    {"open_pull_requests", "Open pull requests"},
    {"bot_pull_requests", "Open ones by bots"},
    {"issues", "Issues"},
    {"releases", "Releases"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Edit sources",
       booleans: @booleans,
       connected: connected?(socket),
       busy: false,
       error: nil,
       add_error: nil,
       review: nil,
       version: nil,
       added: 0
     )
     |> load()}
  end

  # The file the watcher applies, which is the one that gets written.
  defp load(socket) do
    with %{path: path} <- Watcher.status(),
         {:ok, document, version} <- Editor.load(path) do
      assign(socket,
        path: path,
        version: version,
        rows: Enum.map(document["git"], &row("kept-#{&1["keep"]}", &1)),
        others: Map.delete(document, "git"),
        load_error: nil
      )
    else
      nil ->
        message =
          "This server doesn't read a sources file: SOURCES_FILE isn't set in its environment."

        assign(socket, path: nil, rows: [], load_error: message)

      {:error, message} ->
        assign(socket, path: Watcher.status()[:path], rows: [], load_error: message)
    end
  end

  # `item` is the source in the document; `exclude` how its patterns are edited.
  defp row(key, item) do
    %{key: key, item: item, exclude: Enum.join(item["exclude"] || [], "\n")}
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: true}} = socket), do: {:noreply, socket}

  def handle_event(_event, _params, %{assigns: %{load_error: error}} = socket) when error != nil,
    do: {:noreply, socket}

  def handle_event("add", params, socket) do
    url = text(params, "url")

    # Checked here too, so that a password isn't kept in the page.
    case Editor.check_url(url) do
      :ok ->
        number = socket.assigns.added + 1
        item = %{"name" => name(url, socket.assigns.rows), "url" => url, "active" => true}
        rows = socket.assigns.rows ++ [row("new-#{number}", item)]
        {:noreply, socket |> assign(added: number) |> edited(rows)}

      {:error, message} ->
        {:noreply, assign(socket, :add_error, message)}
    end
  end

  def handle_event("remove", params, socket) do
    key = text(params, "key")
    {:noreply, edited(socket, Enum.reject(socket.assigns.rows, &(&1.key == key)))}
  end

  def handle_event("edit", params, socket), do: {:noreply, edited(socket, rows(socket, params))}

  def handle_event("review", params, socket) do
    socket = edited(socket, rows(socket, params))
    %{path: path, version: version} = socket.assigns

    case Editor.preview(path, document(socket), version) do
      {:ok, changes} -> {:noreply, assign(socket, :review, changes)}
      {:error, reason} -> {:noreply, assign(socket, :error, describe(reason))}
    end
  end

  def handle_event("save", _params, %{assigns: %{review: [_ | _]}} = socket) do
    document = document(socket)
    version = socket.assigns.version

    {:noreply,
     socket
     |> assign(busy: true, error: nil)
     |> start_async(:save, fn -> Watcher.save(document, version) end)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:save, result, socket) do
    socket = assign(socket, :busy, false)

    case result do
      {:ok, :ok} ->
        {:noreply, socket |> put_flash(:info, "Sources saved.") |> push_navigate(to: ~p"/")}

      # The reason is on that page, until the file is applied.
      {:ok, {:not_applied, _reason}} ->
        {:noreply,
         socket
         |> put_flash(:error, "The file is saved, but not applied yet.")
         |> push_navigate(to: ~p"/")}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, review: nil, error: describe(reason))}

      {:exit, _reason} ->
        message = "Saving took too long, and may still succeed. Look at the Sources page."
        {:noreply, assign(socket, review: nil, error: message)}
    end
  end

  # Any edit makes the review old.
  defp edited(socket, rows),
    do: assign(socket, rows: rows, review: nil, error: nil, add_error: nil)

  defp rows(socket, params) do
    fields = if is_map(params["repos"]), do: params["repos"], else: %{}

    for row <- socket.assigns.rows do
      case fields[row.key] do
        %{} = values -> update_row(row, values)
        _ -> row
      end
    end
  end

  defp update_row(row, values) do
    booleans = for {name, _label} <- @booleans, into: %{}, do: {name, values[name] == "true"}
    item = Map.merge(row.item, booleans)

    item =
      Map.merge(item, %{"name" => text(values, "name"), "max_age" => text(values, "max_age")})

    exclude = values |> text("exclude") |> sent_lines()

    # Patterns that weren't touched stay as they are, with what a line can't show.
    if exclude == row.exclude |> String.trim() |> sent_lines() do
      %{row | item: item}
    else
      patterns =
        for line <- String.split(exclude, "\n"), line = String.trim(line), line != "", do: line

      %{row | item: Map.put(item, "exclude", patterns), exclude: exclude}
    end
  end

  # Browsers have their own line breaks, also for one within a pattern.
  defp sent_lines(text), do: String.replace(text, ~r/\r\n?/, "\n")

  defp document(socket) do
    git = for %{item: item} <- socket.assigns.rows, do: Map.reject(item, &(&1 == {"max_age", ""}))
    Map.put(socket.assigns.others, "git", git)
  end

  # `https://host/org/repo.git` is "repo", or "repo-2" when that is taken.
  defp name(url, rows) do
    name =
      url
      |> URI.parse()
      |> Map.fetch!(:path)
      |> to_string()
      |> Path.basename(".git")
      |> String.replace(~r/[^A-Za-z0-9._-]/, "-")

    name = if name == "", do: "repo", else: name
    taken = MapSet.new(rows, & &1.item["name"])

    [name]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp text(%{} = params, name) do
    case params[name] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp text(_params, _name), do: ""

  # After a reconnect LiveView sends what was typed to the form with the same id. That
  # must not be one for another version of the file, whose positions mean other sources.
  defp form_version(nil), do: "new"
  defp form_version(hash), do: Base.url_encode64(hash, padding: false)

  defp describe(:changed),
    do: "The file has changed since this page was opened. Reload the page and edit it again."

  defp describe(:not_watched), do: "This server doesn't read a sources file any more."
  defp describe(message), do: message

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:sources}>
      <.header>
        Edit sources
        <:subtitle :if={@path}>
          Git repositories in <code class="break-all">{@path}</code>. Saving writes the file anew,
          without its comments, and applies it at once.
        </:subtitle>
        <:actions>
          <.link navigate={~p"/"} class="btn btn-ghost btn-sm">
            <.icon name="hero-arrow-left" class="size-4" /> Sources
          </.link>
        </:actions>
      </.header>

      <SettingsAccess.notice read_only={@read_only} />

      <div :if={@load_error} id="load-error" role="alert" class="alert alert-error">
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <span class="break-words">{@load_error}</span>
      </div>

      <ul :if={@read_only} id="repos" class="space-y-1 text-sm">
        <li :for={row <- @rows}>
          {row.item["name"]} <span class="opacity-60">{row.item["url"]}</span>
        </li>
      </ul>

      <div :if={!@load_error && !@read_only} class="space-y-4">
        <%!-- A new one after each, as LiveView leaves a focused input as it is. They post,
        and only once connected: the browser would put what was typed in the address. --%>
        <form
          id={"add-repo-#{@added}"}
          method="post"
          phx-submit="add"
          class="flex items-end gap-2"
          autocomplete="off"
        >
          <div class="grow">
            <.input
              id={"add-url-#{@added}"}
              name="url"
              type="url"
              value=""
              label="Add a repository"
              placeholder="https://github.com/my-org/my-repo.git"
              required
            />
          </div>
          <button type="submit" class="btn btn-sm mb-3" disabled={@busy or not @connected}>Add</button>
        </form>

        <p :if={@add_error} id="add-error" role="alert" class="text-sm text-error">{@add_error}</p>

        <form
          id={"repos-form-#{form_version(@version)}"}
          method="post"
          phx-change="edit"
          phx-submit="review"
          class="space-y-3"
        >
          <.repo
            :for={{row, number} <- Enum.with_index(@rows, 1)}
            row={row}
            number={number}
            booleans={@booleans}
            busy={@busy}
          />
          <p :if={@rows == []} class="text-sm opacity-70">No repository yet.</p>

          <p :if={@error} id="edit-error" role="alert" class="break-words text-sm text-error">
            {@error}
          </p>
          <button
            :if={!@review}
            type="submit"
            class="btn btn-sm btn-primary"
            disabled={@busy or not @connected}
          >
            Review changes
          </button>
        </form>

        <section :if={@review} id="review" class="space-y-3 rounded-box border border-base-300 p-4">
          <h2 class="font-semibold">Changes</h2>
          <p :if={@review == []} class="text-sm">None.</p>
          <ul :if={@review != []} class="space-y-1 text-sm">
            <li :for={change <- @review}><code class="break-all">{change}</code></li>
          </ul>
          <button
            :if={@review != []}
            id="save-sources"
            type="button"
            phx-click="save"
            disabled={@busy}
            class="btn btn-sm btn-primary"
          >
            {if @busy, do: "Saving…", else: "Save and apply"}
          </button>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :row, :map, required: true
  attr :number, :integer, required: true
  attr :booleans, :list, required: true
  attr :busy, :boolean, required: true

  defp repo(assigns) do
    assigns = assign(assigns, prefix: "repos[#{assigns.row.key}]", item: assigns.row.item)

    ~H"""
    <fieldset
      id={"repo-#{@row.key}"}
      disabled={@busy}
      class="rounded-box border border-base-300 p-4 text-sm"
    >
      <div class="flex items-center justify-between gap-2">
        <p class="break-all opacity-70">#{@number} {@item["url"]}</p>
        <button
          type="button"
          phx-click="remove"
          phx-value-key={@row.key}
          class="btn btn-ghost btn-xs"
          title="Stops syncing it. What is indexed stays searchable."
        >
          Remove
        </button>
      </div>
      <div class="grid gap-x-4 sm:grid-cols-2">
        <.input
          id={"#{@row.key}-name"}
          name={"#{@prefix}[name]"}
          value={@item["name"]}
          label="Name"
          required
        />
        <.input
          id={"#{@row.key}-max-age"}
          name={"#{@prefix}[max_age]"}
          value={@item["max_age"]}
          label="Pull requests, issues and releases of the last"
          placeholder="2y or 6m, empty for all"
        />
      </div>
      <div class="flex flex-wrap gap-x-4">
        <.input
          :for={{field, label} <- @booleans}
          id={"#{@row.key}-#{field}"}
          type="checkbox"
          name={"#{@prefix}[#{field}]"}
          checked={@item[field] == true}
          label={label}
        />
      </div>
      <.input
        id={"#{@row.key}-exclude"}
        type="textarea"
        name={"#{@prefix}[exclude]"}
        value={@row.exclude}
        label="Paths not to index, one pattern per line (like .gitignore)"
        rows="2"
      />
    </fieldset>
    """
  end
end
