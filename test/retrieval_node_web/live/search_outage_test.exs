defmodule RetrievalNodeWeb.SearchOutageTest do
  # async: false — swaps the global :embedding_impl.
  use RetrievalNodeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias RetrievalNode.Embedding.SwitchableImpl

  setup do
    prev = Application.get_env(:retrieval_node, :embedding_impl)
    Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)
    Application.put_env(:retrieval_node, :embedding_outage, true)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :embedding_impl, prev)
      Application.delete_env(:retrieval_node, :embedding_outage)
    end)
  end

  test "an embedding outage shows a message and keeps the LiveView alive", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search?q=anything")

    assert render(view) =~ "Search is unavailable"
    assert has_element?(view, "#search-form")
    refute has_element?(view, "#results")

    pid = view.pid
    Application.put_env(:retrieval_node, :embedding_outage, false)

    html = render_patch(view, ~p"/search?q=other")
    refute html =~ "Search is unavailable"
    assert view.pid == pid
    assert Process.alive?(pid)
  end
end
