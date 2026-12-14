defmodule RetrievalNodeWeb.MemoriesLiveTest do
  use RetrievalNodeWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias RetrievalNode.Memory.{Browse, Entry}
  alias RetrievalNode.Repo

  defp insert!(attrs) do
    Repo.insert!(
      struct!(Entry, Map.merge(%{kind: "fact", text: "text", board: "board-aaaa"}, attrs))
    )
  end

  defp row_ids(view), do: view |> render() |> ids_in()

  defp ids_in(html) do
    ~r/id="memories-(\d+)"/
    |> Regex.scan(html)
    |> Enum.map(fn [_, id] -> String.to_integer(id) end)
  end

  test "lists newest first; board is its last four characters with the full id in the title",
       %{conn: conn} do
    a = insert!(%{text: "older", board: "mcu-board-1234"})
    b = insert!(%{text: "newer", board: "abc"})
    {:ok, view, _} = live(conn, ~p"/memories")

    assert row_ids(view) == [b.id, a.id]
    row = view |> element("#memories-#{a.id}") |> render()
    assert row =~ ~s(title="mcu-board-1234")
    assert row =~ ">1234<"
    assert view |> element("#memories-#{b.id}") |> render() =~ ">abc<"
  end

  test "marks superseded rows and tombstones, and the hide toggle removes them", %{conn: conn} do
    live = insert!(%{text: "current"})
    old = insert!(%{text: "stale", superseded_by: live.id})
    tomb = insert!(%{kind: "tombstone", text: "reason", refs: [old.id]})
    {:ok, view, _} = live(conn, ~p"/memories")

    assert has_element?(view, "#superseded-#{old.id}", "superseded by ##{live.id}")
    assert has_element?(view, "#hides-#{tomb.id}", "hides ##{old.id}")
    assert row_ids(view) == [tomb.id, old.id, live.id]

    view |> form("#memories-form", %{"hide" => "true"}) |> render_change()
    assert_patch(view, ~p"/memories?hide=true")
    assert row_ids(view) == [live.id]
  end

  test "q, board and scope filter alone and combined, updating the URL", %{conn: conn} do
    a = insert!(%{text: "postgres tuning", board: "b1", scope: "db"})
    b = insert!(%{text: "postgres backups", board: "b2", scope: "ops"})
    c = insert!(%{text: "cooking pasta", board: "b1", scope: "ops"})
    {:ok, view, _} = live(conn, ~p"/memories")

    view |> form("#memories-form", %{"q" => "postgres"}) |> render_change()
    assert_patch(view, ~p"/memories?q=postgres")
    assert row_ids(view) == [b.id, a.id]

    view |> form("#memories-form", %{"board" => "b1"}) |> render_change()
    assert_patch(view, ~p"/memories?q=postgres&board=b1")
    assert row_ids(view) == [a.id]

    view
    |> form("#memories-form", %{"q" => "", "board" => "", "scope" => "ops"})
    |> render_change()

    assert_patch(view, ~p"/memories?scope=ops")
    assert row_ids(view) == [c.id, b.id]

    {:ok, view, _} = live(conn, ~p"/memories?q=postgres&board=b2&scope=ops")
    assert row_ids(view) == [b.id]
  end

  test "board and scope match exactly, whitespace included", %{conn: conn} do
    padded = insert!(%{text: "padded", scope: " ops "})
    plain = insert!(%{text: "plain", scope: "ops"})

    {:ok, view, _} = live(conn, ~p"/memories?#{[scope: " ops "]}")
    assert row_ids(view) == [padded.id]

    {:ok, view, _} = live(conn, ~p"/memories?scope=ops")
    assert row_ids(view) == [plain.id]
  end

  test "a linked filter missing from the options stays selected and survives a form change",
       %{conn: conn} do
    insert!(%{text: "kettle", board: "b1"})
    {:ok, view, _} = live(conn, ~p"/memories?board=ghost&scope=nowhere")

    assert has_element?(view, ~s(#memories-form option[value="ghost"][selected]))
    assert has_element?(view, ~s(#memories-form option[value="nowhere"][selected]))

    view |> form("#memories-form", %{"q" => "kettle"}) |> render_change()
    assert_patch(view, ~p"/memories?q=kettle&board=ghost&scope=nowhere")
  end

  test "pagination reveals older rows without duplicates", %{conn: conn} do
    for i <- 1..(Browse.page_size() + 3), do: insert!(%{text: "m#{i}"})
    {:ok, view, _} = live(conn, ~p"/memories")

    first = row_ids(view)
    assert length(first) == Browse.page_size()
    assert has_element?(view, "#load-more")

    view |> element("#load-more") |> render_click()
    all = row_ids(view)
    assert length(all) == Browse.page_size() + 3
    assert all == Enum.uniq(all)
    assert all == Enum.sort(all, :desc)
    refute has_element?(view, "#load-more")
  end

  test "hostile params do not crash", %{conn: conn} do
    insert!(%{text: "hello"})

    for qs <- [
          "q=%26%7C!()%22%27%3A*",
          "q=" <> String.duplicate("a", 5000),
          "q=a%00b",
          "board=nope",
          "cursor=abc",
          "cursor=99999999999999999999999",
          "q[]=x&board[a]=b"
        ] do
      assert {:ok, _view, html} = live(conn, "/memories?" <> qs)
      assert html =~ "memories-form"
    end

    {:ok, view, _} = live(conn, ~p"/memories?board=nope")
    assert has_element?(view, "#memories-empty")
  end

  test "empty state when there are no memories", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memories")
    assert has_element?(view, "#memories-empty")
  end

  test "text is escaped and long text is expandable", %{conn: conn} do
    m = insert!(%{text: "<script>alert(1)</script>"})
    long = insert!(%{text: String.duplicate("word ", 100) <> "THE-END"})
    {:ok, view, html} = live(conn, ~p"/memories")

    refute html =~ "<script>alert"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert has_element?(view, "#memories-#{m.id}")
    assert has_element?(view, "#text-#{long.id}", "THE-END")
  end

  test "shows whether a memory has an embedding", %{conn: conn} do
    a = insert!(%{})
    b = insert!(%{})

    Repo.update_all(from(e in Entry, where: e.id == ^b.id),
      set: [embedding: Pgvector.new(List.duplicate(0.1, 384))]
    )

    {:ok, view, _} = live(conn, ~p"/memories")
    assert has_element?(view, "#pending-#{a.id}")
    assert has_element?(view, "#embedded-#{b.id}")
  end

  test "has no write controls", %{conn: conn} do
    for _ <- 0..Browse.page_size(), do: insert!(%{})
    {:ok, view, _} = live(conn, ~p"/memories")
    html = view |> element("main") |> render()

    clicks = ~r/phx-click="([^"]*)"/ |> Regex.scan(html) |> Enum.map(&List.last/1)
    assert Enum.all?(clicks, &(&1 in ["more"]))
    assert clicks == ["more"]
    refute html =~ ~r/forget|delete|remove/i
    refute has_element?(view, "[phx-click*=forget]")
  end

  test "every page links to Memories", %{conn: conn} do
    for path <- [~p"/", ~p"/search", ~p"/memories"] do
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, ~s(header a[href="/memories"]), "Memories")
    end
  end
end
