defmodule RetrievalNodeWeb.SourcesEditLiveTest do
  # async: false: the watcher has a name, and the application env.
  use RetrievalNodeWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile
  alias RetrievalNode.SourcesFile.Watcher

  @moduletag :tmp_dir

  @body """
  [[git]]
  name = "a"
  url = "https://me:s3cret@github.com/o/a.git"
  exclude = ["docs/*", "!docs/adr"]

  [[git]]
  name = "b"
  url = "https://github.com/o/b.git"
  pull_requests = true
  max_age = "2y"

  [[jira]]
  project = "ENG"
  parent = true

  [drive]
  include = ["0A"]

  [[drive.include_labels]]
  label = "Class"
  values = ["Public", "For us, too"]
  """

  setup %{tmp_dir: dir} do
    Application.put_env(:retrieval_node, :settings_writable, true)
    on_exit(fn -> Application.delete_env(:retrieval_node, :settings_writable) end)

    path = Path.join(dir, "sources.toml")
    File.write!(path, @body)
    %{path: path}
  end

  defp watch(path) do
    start_supervised!({Watcher, path: path, interval_ms: :timer.hours(1)})
    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/sources/edit")
    view
  end

  defp review(view, repos \\ %{}),
    do: view |> form("form[phx-submit=review]", %{"sources" => repos}) |> render_submit()

  defp add(view, url),
    do: view |> form("form[phx-submit=add]", %{"url" => url}) |> render_submit()

  defp save(view) do
    capture_log(fn ->
      view |> element("#save-sources") |> render_click()
      assert_redirect(view, "/")
    end)
  end

  defp entries(path) do
    {:ok, entries} = SourcesFile.load(path)
    Map.new(entries, &{&1.name, &1})
  end

  test "a repository is added, another changed and removed, and the rest stays", ctx do
    watch(ctx.path)
    before = entries(ctx.path)
    view = open(ctx.conn)

    add(view, "https://github.com/o/c.git")
    add(view, "https://github.com/p/c")
    view |> element("#source-git-1 button", "Remove") |> render_click()

    review(view, %{"git-0" => %{"active" => "false"}, "new-1" => %{"issues" => "true"}})
    assert has_element?(view, "#review", "c-2")
    assert File.read!(ctx.path) == @body

    capture_log(fn ->
      view |> element("#save-sources") |> render_click()
      flash = assert_redirect(view, "/")
      assert flash["info"] == "Sources saved."
    end)

    saved = entries(ctx.path)
    assert Enum.sort(Map.keys(saved)) == ["Google Drive", "Jira: ENG", "a", "c", "c-2"]
    # Its url is back, and the patterns nobody edited are the same.
    assert saved["a"] == %{before["a"] | active: false}
    assert saved["c"].options == %{"issues" => true}
    for name <- ["Google Drive", "Jira: ENG"], do: assert(saved[name] == before[name])
    assert %{active: true} = Repo.get_by!(Source, name: "c")
    assert Watcher.status().error == nil
  end

  test "every option of a repository has a field", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)

    for option <- SourcesFile.git_options(),
        do: assert(has_element?(view, ~s([name="sources[git-0][#{option}]"])), option)
  end

  test "patterns are edited as lines", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"git-1" => %{"exclude" => "docs/*\r\n\r\n  !docs/adr  "}})
    save(view)
    assert entries(path)["b"].options["exclude"] == ["docs/*", "!docs/adr"]
  end

  test "no password reaches the page, its process or the log", %{conn: conn, path: path} do
    watch(path)
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        {:ok, view, html} = live(conn, ~p"/sources/edit")
        assert html =~ "https://…@github.com/o/a.git"
        html = html <> review(view, %{"git-0" => %{"name" => "renamed"}})
        refute html =~ "s3cret"
        refute inspect(:sys.get_state(view.pid), limit: :infinity) =~ "s3cret"
      end)

    refute log =~ "s3cret"
  end

  test "an url that isn't allowed isn't kept", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    for url <- ["file:///srv/x.git", "https://me:pass-w0rd@h/x"] do
      log = capture_log(fn -> add(view, url) end)
      assert log =~ "HANDLE EVENT"
      refute log =~ "pass-w0rd"
      assert has_element?(view, "#add-error", "https:// URL without a user")
      refute has_element?(view, "#source-new-1")
      refute inspect(:sys.get_state(view.pid), limit: :infinity) =~ "pass-w0rd"
    end
  end

  # Without LiveView to take it, the browser would put what was typed in the address.
  test "no form can be sent before the page is connected", %{conn: conn, path: path} do
    watch(path)
    html = conn |> get(~p"/sources/edit") |> html_response(200) |> LazyHTML.from_document()
    forms = LazyHTML.query(html, "main form")
    assert LazyHTML.attribute(forms, "method") == ["post", "post", "post"]
    assert Enum.empty?(LazyHTML.query(html, "main button[type=submit]:not([disabled])"))
    refute conn |> open() |> has_element?("main button[type=submit][disabled]")
  end

  test "a pattern with a line break in it stays when it isn't touched", ctx do
    pattern = ~S("dir\r\nfile", "a\rb", "c\nd")
    File.write!(ctx.path, String.replace(@body, ~s("docs/*", "!docs/adr"), pattern))
    watch(ctx.path)
    view = open(ctx.conn)
    sent = "dir\r\nfile\r\na\r\nb\r\nc\r\nd"
    review(view, %{"git-0" => %{"name" => "z", "exclude" => sent}})
    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
    assert entries(ctx.path)["z"].options["exclude"] == ["dir\r\nfile", "a\rb", "c\nd"]
  end

  test "what the max_age field suggests is accepted", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)

    assert has_element?(
             view,
             ~s([name="sources[git-1][max_age]"][placeholder="2y or 6m, empty for all"])
           )

    for max_age <- ["6m", ""] do
      review(view, %{"git-1" => %{"max_age" => max_age}})
      assert has_element?(view, "#save-sources")
    end

    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
    assert entries(path)["b"].options == %{"pull_requests" => true}
  end

  test "what the file doesn't allow is said, and can't be saved", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"git-0" => %{"max_age" => "2y"}})
    assert has_element?(view, "#edit-error", "[[git]] #1: `max_age` needs")
    refute has_element?(view, "#save-sources")

    render_hook(view, "save", %{})
    assert File.read!(path) == @body
  end

  test "an edit after the review takes it away", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"git-0" => %{"name" => "z"}})
    assert has_element?(view, "#save-sources")

    view
    |> form("form[phx-submit=review]")
    |> render_change(%{"sources" => %{"git-0" => %{"name" => "y"}}})

    refute has_element?(view, "#save-sources")
    render_hook(view, "save", %{})
    assert File.read!(path) == @body
  end

  test "a file changed meanwhile isn't overwritten", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"git-0" => %{"name" => "z"}})
    other = @body <> "# another edit\n"
    File.write!(path, other)
    view |> element("#save-sources") |> render_click()
    render_async(view)
    assert has_element?(view, "#edit-error", "Reload the page")
    assert File.read!(path) == other
  end

  test "an inactive one is taken out of the file", %{conn: conn, path: path} do
    File.write!(
      path,
      @body <> "\n[[git]]\nname = \"old\"\nurl = \"https://h/old\"\nactive = false\n"
    )

    {:ok, entries} = SourcesFile.load(path)
    {:ok, _changes} = SourcesFile.apply(entries)
    watch(path)
    view = open(conn)
    view |> element("#source-git-2 button", "Remove") |> render_click()
    review(view)
    assert has_element?(view, "#review", "not listed any more: old (already inactive)")
    view |> element("#save-sources") |> render_click()
    assert_redirect(view, "/")
    refute is_map_key(entries(path), "old")
  end

  test "what the database can't hold isn't saved", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"git-0" => %{"exclude" => "a\0b"}})
    assert has_element?(view, "#edit-error", "NUL")
    assert File.read!(path) == @body
  end

  test "Jira projects are added, changed and removed", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    view |> form("form[phx-submit=add_jira]", %{"project" => " ops "}) |> render_submit()
    review(view, %{"new-1" => %{"assignee" => "true"}, "jira-0" => %{"reporter" => "true"}})
    save(view)

    assert %{"Jira: OPS" => ops, "Jira: ENG" => %{fields: ["reporter", "parent"]}} = entries(path)
    assert %{identifier: "OPS", fields: ["assignee"], active: true} = ops

    view = open(conn)
    view |> element("#source-jira-0 button", "Remove") |> render_click()
    review(view)
    save(view)
    refute is_map_key(entries(path), "Jira: ENG")
  end

  test "Drive's scope and label filters are edited", %{conn: conn, path: path} do
    {:ok, entries} = SourcesFile.load(path)
    {:ok, _changes} = SourcesFile.apply(entries)
    watch(path)
    view = open(conn)
    view |> element("#source-label-0 button", "Remove") |> render_click()
    view |> element("#add-label") |> render_click()
    view |> element("#add-label") |> render_click()
    view |> element("#source-new-2 button", "Remove") |> render_click()

    review(view, %{
      "drive-0" => %{
        "my_drive" => "false",
        "shared_with_me" => "true",
        "include" =>
          "0A\nhttps://drive.google.com/drive/folders/1b_C-d?usp=sharing\n" <>
            "https://drive.google.com/drive/u/0/folders/2x"
      },
      "new-1" => %{"label" => "Team", "values" => "x\n", "unlabeled" => "true"}
    })

    # What is no longer filtered is said.
    assert has_element?(
             view,
             "#review",
             ~s(label filter "Class": "For us, too" or "Public" -> none)
           )

    assert has_element?(view, "#review", "include +1b_C-d +2x")
    save(view)

    assert entries(path)["Google Drive"].config == %{
             "my_drive" => false,
             "shared_with_me" => true,
             "include" => ["0A", "1b_C-d", "2x"],
             "include_labels" => [%{"label" => "Team", "values" => ["x"], "unlabeled" => true}]
           }
  end

  # Without any in the file, `SourcesFile` leaves those in the database as they are.
  test "the last ones of Jira and Drive in the file can't be taken out", ctx do
    watch(ctx.path)
    view = open(ctx.conn)
    view |> form("form[phx-submit=add_jira]", %{"project" => "no key"}) |> render_submit()

    for key <- ["jira-0", "drive-0"] do
      refute has_element?(view, "#source-#{key} button")
      render_hook(view, "remove", %{"key" => key})
      assert has_element?(view, "#source-#{key}", "turn \"Sync\" off")
    end

    view |> element("#source-new-1 button", "Remove") |> render_click()
    review(view, %{"jira-0" => %{"active" => "false"}, "drive-0" => %{"active" => "false"}})
    save(view)

    assert %{"Jira: ENG" => %{active: false}, "Google Drive" => %{active: false}} =
             entries(ctx.path)
  end

  # LiveView keeps what is in the focused input, so "none" has to be another page.
  test "after a reconnect, all edits are there again or the page is new", ctx do
    watch(ctx.path)
    keys = ["git-0", "git-1", "jira-0", "drive-0", "label-0"]
    sent = for key <- keys, into: %{}, do: {key, %{"name" => "typed", "include" => "typed"}}
    view = open(ctx.conn)
    assert has_element?(view, "#sources-form[phx-auto-recover=recover]")
    version = version(view)

    render_hook(view, "recover", %{"version" => version, "sources" => sent})
    assert has_element?(view, "#git-0-name[value=typed]")

    for params <- [
          %{"version" => version, "sources" => Map.put(sent, "new-1", %{"label" => "A"})},
          %{"version" => version, "sources" => Map.delete(sent, "label-0")},
          %{"version" => version},
          %{"sources" => sent}
        ],
        do: assert_new_page(open(ctx.conn), params)

    File.write!(ctx.path, @body <> "# changed\n")
    view = open(ctx.conn)
    assert version(view) != version
    assert_new_page(view, %{"version" => version, "sources" => sent})
  end

  defp version(view) do
    [_, version] = Regex.run(~r/name="version" value="([^"]+)"/, render(view))
    version
  end

  defp assert_new_page(view, params) do
    render_hook(view, "recover", params)
    assert assert_redirect(view, "/sources/edit")["error"] =~ "connection was lost"
  end

  # The file can hold a password, which a plain hash would let a reader guess.
  test "the version in the page isn't the file's hash", %{conn: conn, path: path} do
    watch(path)
    hash = :crypto.hash(:sha256, @body)
    html = conn |> open() |> render()

    for encoded <- [Base.url_encode64(hash, padding: false), Base.encode16(hash, case: :lower)],
        do: refute(html =~ encoded)
  end

  test "Drive is added once, and taken out again with its filters", %{conn: conn, path: path} do
    File.write!(path, "[[git]]\nname = \"a\"\nurl = \"https://h/a\"\n")
    watch(path)
    view = open(conn)
    render_hook(view, "add_label", %{})
    refute has_element?(view, "#source-new-1")

    view |> element("#add-drive") |> render_click()
    render_hook(view, "add_drive", %{})
    view |> element("#add-label") |> render_click()
    assert has_element?(view, "#source-new-2")
    view |> element("#source-new-1 button", "Remove") |> render_click()
    refute has_element?(view, "#source-new-2")

    view |> element("#add-drive") |> render_click()
    review(view)
    save(view)

    assert entries(path)["Google Drive"].config ==
             %{"my_drive" => true, "shared_with_me" => false, "include" => []}
  end

  test "crafted events change nothing and don't stop the page", %{conn: conn, path: path} do
    {:ok, entries} = SourcesFile.load(path)
    {:ok, _changes} = SourcesFile.apply(entries)
    watch(path)
    view = open(conn)

    for {event, params} <- [
          {"edit", %{"sources" => "x"}},
          {"edit", %{"sources" => %{"git-0" => "x", "nope" => %{"name" => "x"}}}},
          {"add", %{"url" => ["x"]}},
          {"remove", %{"key" => %{}}},
          {"add_jira", %{"project" => %{}}},
          {"remove", %{"key" => "new-1"}},
          {"nope", %{}}
        ] do
      render_hook(view, event, params)
    end

    review(view)
    assert has_element?(view, "#review", "None.")
  end

  test "a file that is invalid, or none, can't be edited", %{conn: conn, path: path} do
    assert has_element?(open(conn), "#load-error", "SOURCES_FILE")
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#edit-sources")

    File.write!(path, "[[git]")
    capture_log(fn -> watch(path) end)
    view = open(conn)
    assert has_element?(view, "#load-error", "not valid TOML")
    render_hook(view, "add", %{"url" => "https://h/x"})
    refute has_element?(view, "form[phx-submit=review]")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#edit-sources")
  end

  test "a file that isn't there is started", %{conn: conn, tmp_dir: dir} do
    path = Path.join(dir, "new.toml")
    capture_log(fn -> watch(path) end)
    view = open(conn)
    add(view, "https://github.com/o/c.git")
    review(view)
    save(view)
    assert Map.keys(entries(path)) == ["c"]
  end

  test "read-only, the page lists the repositories without controls", %{conn: conn, path: path} do
    watch(path)
    Application.delete_env(:retrieval_node, :settings_writable)
    view = open(conn)
    assert has_element?(view, "#repos", "https://…@github.com/o/a.git")
    refute has_element?(view, "form")

    for {event, params} <- [
          {"add", %{"url" => "https://github.com/o/c.git"}},
          {"remove", %{"key" => "git-0"}},
          {"review", %{"sources" => %{"git-0" => %{"name" => "z"}}}},
          {"save", %{}}
        ] do
      render_hook(view, event, params)
      assert has_element?(view, "#flash-error", "read-only")
    end

    assert File.read!(path) == @body
  end
end
