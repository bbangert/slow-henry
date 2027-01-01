defmodule RetrievalNodeWeb.SourcesEditLive do
  @moduledoc """
  Edits the sources in `sources.toml`.

  What is edited are the rows of `SourcesForm`, made of a document (`SourcesFile.Editor`)
  that holds no password. Nothing
  is written before the changes were shown: every edit takes the review away, and
  `SourcesFile.Watcher.save/2` validates the document again, refuses it when the file has
  changed since the page was loaded, and applies it.
  """
  use RetrievalNodeWeb, :live_view

  alias RetrievalNode.SourcesFile.{Editor, Watcher}
  alias RetrievalNodeWeb.{SettingsAccess, SourcesForm}

  on_mount SettingsAccess

  @git_booleans [
    {"active", "Sync"},
    {"pull_requests", "Merged pull requests"},
    {"open_pull_requests", "Open pull requests"},
    {"bot_pull_requests", "Open ones by bots"},
    {"issues", "Issues"},
    {"releases", "Releases"}
  ]
  @jira_booleans [
    {"active", "Sync"},
    {"assignee", "Assignee"},
    {"reporter", "Reporter"},
    {"parent", "Parent (epic)"}
  ]
  @drive_booleans [
    {"active", "Sync"},
    {"my_drive", "Docs the account owns"},
    {"shared_with_me", "Docs shared directly with it"}
  ]
  @new_drive %{"active" => true, "my_drive" => true, "shared_with_me" => false}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Edit sources",
       connected: connected?(socket),
       busy: false,
       error: nil,
       add_error: nil,
       review: nil,
       version: nil,
       added: 0,
       add_forms: %{git: 0, jira: 0}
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
        rows: SourcesForm.rows(document),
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

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: true}} = socket), do: {:noreply, socket}

  def handle_event(_event, _params, %{assigns: %{load_error: error}} = socket) when error != nil,
    do: {:noreply, socket}

  def handle_event("add", params, socket) do
    url = SourcesForm.text(params, "url")

    # Checked here too, so that a password isn't kept in the page.
    case Editor.check_url(url) do
      :ok ->
        item = %{"name" => name(url, socket.assigns.rows), "url" => url, "active" => true}
        {:noreply, socket |> add(:git, item) |> new_form(:git)}

      {:error, message} ->
        {:noreply, assign(socket, :add_error, message)}
    end
  end

  def handle_event("add_jira", params, socket) do
    project = params |> SourcesForm.text("project") |> String.upcase()
    item = %{"project" => project, "active" => true}
    {:noreply, socket |> add(:jira, item) |> new_form(:jira)}
  end

  def handle_event("add_drive", _params, socket) do
    if drive?(socket.assigns.rows),
      do: {:noreply, socket},
      else: {:noreply, add(socket, :drive, @new_drive)}
  end

  def handle_event("add_label", _params, socket) do
    if drive?(socket.assigns.rows),
      do: {:noreply, add(socket, :label, %{"label" => "", "unlabeled" => false})},
      else: {:noreply, socket}
  end

  def handle_event("remove", params, socket) do
    rows = socket.assigns.rows
    key = SourcesForm.text(params, "key")
    row = Enum.find(rows, &(&1.key == key))

    if row && SourcesForm.removable?(rows, row),
      do: {:noreply, edited(socket, SourcesForm.remove(rows, row))},
      else: {:noreply, socket}
  end

  def handle_event("edit", params, socket), do: {:noreply, edit(socket, params)}

  # What LiveView sends by itself after a reconnect. The page is as in the file again, and
  # a part of the changes (without a new label filter, say) is worse than none, as are
  # changes of another version of the file, whose positions mean other sources.
  #
  # None means a new page: in this one LiveView keeps what is in the focused input.
  def handle_event("recover", params, socket) do
    %{rows: rows, version: version} = socket.assigns

    if params["version"] == form_version(version) and
         SourcesForm.same_rows?(rows, params["sources"]) do
      {:noreply, edit(socket, params)}
    else
      message = "The connection was lost. Changes that weren't saved have to be made again."
      {:noreply, socket |> put_flash(:error, message) |> push_navigate(to: ~p"/sources/edit")}
    end
  end

  def handle_event("review", params, socket) do
    socket = edit(socket, params)
    %{path: path, version: version} = socket.assigns

    case Editor.preview(path, SourcesForm.document(socket.assigns.rows), version) do
      {:ok, changes} -> {:noreply, assign(socket, :review, changes)}
      {:error, reason} -> {:noreply, assign(socket, :error, describe(reason))}
    end
  end

  def handle_event("save", _params, %{assigns: %{review: [_ | _]}} = socket) do
    document = SourcesForm.document(socket.assigns.rows)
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

  defp edit(socket, params),
    do: edited(socket, SourcesForm.update(socket.assigns.rows, params["sources"]))

  defp add(socket, kind, item) do
    number = socket.assigns.added + 1
    row = SourcesForm.row("new-#{number}", kind, item)
    socket |> assign(added: number) |> edited(socket.assigns.rows ++ [row])
  end

  # Empty: LiveView leaves a focused input as it is, but not one with another id.
  defp new_form(socket, kind),
    do: update(socket, :add_forms, &Map.update!(&1, kind, fn number -> number + 1 end))

  defp drive?(rows), do: Enum.any?(rows, &(&1.kind == :drive))

  defp of(rows, kind), do: Enum.filter(rows, &(&1.kind == kind))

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
    taken = MapSet.new(of(rows, :git), & &1.item["name"])

    [name]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  # Keyed: a plain hash of the file would let a reader try passwords against it.
  defp form_version(nil), do: "new"

  defp form_version(hash) do
    key = RetrievalNodeWeb.Endpoint.config(:secret_key_base)
    :hmac |> :crypto.mac(:sha256, key, hash) |> Base.url_encode64(padding: false)
  end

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
          The sources in <code class="break-all">{@path}</code>. Saving writes the file anew,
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
        <li :for={row <- of(@rows, :git)}>
          {row.item["name"]} <span class="opacity-60">{row.item["url"]}</span>
        </li>
        <li :for={row <- of(@rows, :jira)}>Jira project {row.item["project"]}</li>
        <li :if={drive?(@rows)}>Google Drive</li>
      </ul>

      <div :if={!@load_error && !@read_only} class="space-y-4">
        <%!-- The forms post, and only once connected: the browser would put what was typed in
        the address. --%>
        <form
          id="sources-form"
          method="post"
          phx-change="edit"
          phx-submit="review"
          phx-auto-recover="recover"
          class="space-y-4"
        >
          <input type="hidden" name="version" value={form_version(@version)} />
          <h2 class="font-semibold">Git repositories</h2>
          <.source
            :for={{row, number} <- Enum.with_index(of(@rows, :git), 1)}
            row={row}
            title={"##{number} #{row.item["url"]}"}
            removable
            busy={@busy}
          >
            <div class="grid gap-x-4 sm:grid-cols-2">
              <.input {field(row, "name")} label="Name" required />
              <.input
                {field(row, "max_age")}
                label="Pull requests, issues and releases of the last"
                placeholder="2y or 6m, empty for all"
              />
            </div>
            <.checkboxes row={row} booleans={git_booleans()} />
            <.input
              {lines(row, "exclude")}
              label="Paths not to index, one pattern per line (like .gitignore)"
            />
          </.source>

          <h2 class="font-semibold">Jira projects</h2>
          <.source
            :for={{row, number} <- Enum.with_index(of(@rows, :jira), 1)}
            row={row}
            title={"##{number} #{row.item["project"]}"}
            removable={SourcesForm.removable?(@rows, row)}
            busy={@busy}
          >
            <.checkboxes row={row} booleans={jira_booleans()} />
          </.source>

          <h2 class="font-semibold">Google Drive</h2>
          <.source
            :for={row <- of(@rows, :drive)}
            row={row}
            title="Google Docs of the connected account"
            removable={SourcesForm.removable?(@rows, row)}
            busy={@busy}
          >
            <.checkboxes row={row} booleans={drive_booleans()} />
            <.input
              {lines(row, "include")}
              label="Shared drives and folders, with all below them: one address or id per line"
            />
          </.source>
          <.source
            :for={{row, number} <- Enum.with_index(of(@rows, :label), 1)}
            row={row}
            title={"Label filter ##{number}: only index Docs with"}
            removable
            busy={@busy}
          >
            <.input {field(row, "label")} label="Drive label (its title)" required />
            <.input {lines(row, "values")} label="Choices that pass, one per line" />
            <.checkboxes row={row} booleans={[{"unlabeled", "Docs without the label pass"}]} />
          </.source>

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

        <section id="add-sources" class="space-y-2 border-t border-base-300 pt-4">
          <h2 class="font-semibold">Add a source</h2>
          <form
            id={"add-repo-#{@add_forms.git}"}
            method="post"
            phx-submit="add"
            class="flex items-end gap-2"
            autocomplete="off"
          >
            <div class="grow">
              <.input
                id={"add-url-#{@add_forms.git}"}
                name="url"
                type="url"
                value=""
                label="Git repository"
                placeholder="https://github.com/my-org/my-repo.git"
                required
              />
            </div>
            <button type="submit" class="btn btn-sm mb-3" disabled={@busy or not @connected}>Add</button>
          </form>
          <p :if={@add_error} id="add-error" role="alert" class="text-sm text-error">{@add_error}</p>
          <form
            id={"add-jira-#{@add_forms.jira}"}
            method="post"
            phx-submit="add_jira"
            class="flex items-end gap-2"
            autocomplete="off"
          >
            <div class="grow">
              <.input
                id={"add-project-#{@add_forms.jira}"}
                name="project"
                value=""
                label="Jira project"
                placeholder="Its key, like ENG"
                required
              />
            </div>
            <button type="submit" class="btn btn-sm mb-3" disabled={@busy or not @connected}>Add</button>
          </form>
          <button
            :if={!drive?(@rows)}
            id="add-drive"
            type="button"
            phx-click="add_drive"
            disabled={@busy}
            class="btn btn-sm"
          >
            Google Drive
          </button>
          <button
            :if={drive?(@rows)}
            id="add-label"
            type="button"
            phx-click="add_label"
            disabled={@busy}
            class="btn btn-sm"
          >
            Label filter for Google Drive
          </button>
          <p class="text-sm opacity-70">
            Jira and Google Drive are connected on the
            <.link navigate={~p"/settings"} class="link">settings page</.link>.
            Label filters need one more Google scope: see "Label filters" in deploy/README.md.
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp git_booleans, do: @git_booleans
  defp jira_booleans, do: @jira_booleans
  defp drive_booleans, do: @drive_booleans

  # The attributes of an `<.input>` for a field of a row.
  defp field(row, name) do
    %{id: "#{row.key}-#{name}", name: "sources[#{row.key}][#{name}]", value: row.item[name]}
  end

  defp lines(row, name),
    do: row |> field(name) |> Map.merge(%{type: "textarea", value: row.lines[name], rows: "2"})

  attr :row, :map, required: true
  attr :title, :string, required: true
  attr :removable, :boolean, default: false
  attr :busy, :boolean, required: true
  slot :inner_block, required: true

  defp source(assigns) do
    ~H"""
    <fieldset
      id={"source-#{@row.key}"}
      disabled={@busy}
      class="rounded-box border border-base-300 p-4 text-sm"
    >
      <div class="flex items-center justify-between gap-2">
        <p class="break-all opacity-70">{@title}</p>
        <button
          :if={@removable}
          type="button"
          phx-click="remove"
          phx-value-key={@row.key}
          class="btn btn-ghost btn-xs"
        >
          Remove
        </button>
        <span :if={!@removable} class="text-xs opacity-70">To stop it, turn "Sync" off.</span>
      </div>
      {render_slot(@inner_block)}
    </fieldset>
    """
  end

  attr :row, :map, required: true
  attr :booleans, :list, required: true

  defp checkboxes(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-x-4">
      <.input
        :for={{name, label} <- @booleans}
        {field(@row, name)}
        type="checkbox"
        value="true"
        checked={@row.item[name] == true}
        label={label}
      />
    </div>
    """
  end
end
