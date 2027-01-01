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
    do: view |> form("form[phx-submit=review]", %{"repos" => repos}) |> render_submit()

  defp add(view, url),
    do: view |> form("form[phx-submit=add]", %{"url" => url}) |> render_submit()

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
    view |> element("#repo-kept-1 button", "Remove") |> render_click()

    review(view, %{"kept-0" => %{"active" => "false"}, "new-1" => %{"issues" => "true"}})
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
        do: assert(has_element?(view, ~s([name="repos[kept-0][#{option}]"])), option)
  end

  test "patterns are edited as lines", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"kept-1" => %{"exclude" => "docs/*\r\n\r\n  !docs/adr  "}})
    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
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
        html = html <> review(view, %{"kept-0" => %{"name" => "renamed"}})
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
      refute has_element?(view, "#repo-new-1")
      refute inspect(:sys.get_state(view.pid), limit: :infinity) =~ "pass-w0rd"
    end
  end

  # Without LiveView to take it, the browser would put what was typed in the address.
  test "no form can be sent before the page is connected", %{conn: conn, path: path} do
    watch(path)
    html = conn |> get(~p"/sources/edit") |> html_response(200) |> LazyHTML.from_document()
    forms = LazyHTML.query(html, "main form")
    assert Enum.count(forms) == 2
    assert LazyHTML.attribute(forms, "method") == ["post", "post"]
    assert Enum.empty?(LazyHTML.query(html, "main button[type=submit]:not([disabled])"))
    refute conn |> open() |> has_element?("main button[type=submit][disabled]")
  end

  test "a pattern with a line break in it stays when it isn't touched", ctx do
    pattern = ~S("dir\r\nfile", "a\rb", "c\nd")
    File.write!(ctx.path, String.replace(@body, ~s("docs/*", "!docs/adr"), pattern))
    watch(ctx.path)
    view = open(ctx.conn)
    sent = "dir\r\nfile\r\na\r\nb\r\nc\r\nd"
    review(view, %{"kept-0" => %{"name" => "z", "exclude" => sent}})
    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
    assert entries(ctx.path)["z"].options["exclude"] == ["dir\r\nfile", "a\rb", "c\nd"]
  end

  test "what the max_age field suggests is accepted", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    assert has_element?(view, ~s(#kept-1-max-age[placeholder="2y or 6m, empty for all"]))

    for max_age <- ["6m", ""] do
      review(view, %{"kept-1" => %{"max_age" => max_age}})
      assert has_element?(view, "#save-sources")
    end

    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
    assert entries(path)["b"].options == %{"pull_requests" => true}
  end

  test "what the file doesn't allow is said, and can't be saved", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"kept-0" => %{"max_age" => "2y"}})
    assert has_element?(view, "#edit-error", "[[git]] #1: `max_age` needs")
    refute has_element?(view, "#save-sources")

    render_hook(view, "save", %{})
    assert File.read!(path) == @body
  end

  test "an edit after the review takes it away", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"kept-0" => %{"name" => "z"}})
    assert has_element?(view, "#save-sources")

    view
    |> form("form[phx-submit=review]")
    |> render_change(%{"repos" => %{"kept-0" => %{"name" => "y"}}})

    refute has_element?(view, "#save-sources")
    render_hook(view, "save", %{})
    assert File.read!(path) == @body
  end

  test "a file changed meanwhile isn't overwritten", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"kept-0" => %{"name" => "z"}})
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
    view |> element("#repo-kept-2 button", "Remove") |> render_click()
    review(view)
    assert has_element?(view, "#review", "not listed any more: old (already inactive)")
    view |> element("#save-sources") |> render_click()
    assert_redirect(view, "/")
    refute is_map_key(entries(path), "old")
  end

  test "what was typed isn't sent to a form of another version", %{conn: conn, path: path} do
    watch(path)
    id = fn -> conn |> open() |> render() |> then(&Regex.run(~r/id="repos-form-[^"]+"/, &1)) end
    first = id.()
    assert first != nil and id.() == first
    File.write!(path, @body <> "# changed\n")
    assert id.() != first
  end

  test "what the database can't hold isn't saved", %{conn: conn, path: path} do
    watch(path)
    view = open(conn)
    review(view, %{"kept-0" => %{"exclude" => "a\0b"}})
    assert has_element?(view, "#edit-error", "NUL")
    assert File.read!(path) == @body
  end

  test "crafted events change nothing and don't stop the page", %{conn: conn, path: path} do
    {:ok, entries} = SourcesFile.load(path)
    {:ok, _changes} = SourcesFile.apply(entries)
    watch(path)
    view = open(conn)

    for {event, params} <- [
          {"edit", %{"repos" => "x"}},
          {"edit", %{"repos" => %{"kept-0" => "x", "nope" => %{"name" => "x"}}}},
          {"add", %{"url" => ["x"]}},
          {"remove", %{"key" => %{}}},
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
    capture_log(fn -> view |> element("#save-sources") |> render_click() end)
    capture_log(fn -> assert_redirect(view, "/") end)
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
          {"remove", %{"key" => "kept-0"}},
          {"review", %{"repos" => %{"kept-0" => %{"name" => "z"}}}},
          {"save", %{}}
        ] do
      render_hook(view, event, params)
      assert has_element?(view, "#flash-error", "read-only")
    end

    assert File.read!(path) == @body
  end
end
