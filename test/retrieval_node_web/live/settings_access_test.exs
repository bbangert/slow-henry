defmodule RetrievalNodeWeb.SettingsAccessTest do
  @moduledoc """
  The rule: a page that changes credentials or sources refuses every event unless
  `SETTINGS_WRITABLE` is set. Pages and events are found by themselves: a new one is
  covered, or fails here until it is listed as harmless.
  """
  # async: false: the application env.
  use RetrievalNodeWeb.ConnCase, async: false
  use RetrievalNode.SecretsCase

  import Phoenix.LiveViewTest

  alias RetrievalNodeWeb.SettingsAccess

  # What everybody who reaches the port may use: events of pages without the guard,
  # and routes that aren't pages. Nothing that changes credentials or sources: that
  # goes on a guarded page, or checks `SettingsAccess.read_only?/0` and has a test.
  @unguarded_events %{
    RetrievalNodeWeb.SourcesLive => ["sync"],
    RetrievalNodeWeb.SourceLive => ["filter"],
    RetrievalNodeWeb.SearchLive => ["search"],
    RetrievalNodeWeb.MemoriesLive => ["filter", "more"]
  }
  # The callback: google_consent_test.exs.
  @other_routes [{:get, "/google/callback"}, {:get, "/healthz"}]

  defp pages do
    for %{metadata: %{phoenix_live_view: {view, _action, _opts, _session}}, path: path} <-
          RetrievalNodeWeb.Router.__routes__(),
        String.starts_with?(inspect(view), "RetrievalNodeWeb."),
        do: {view, path}
  end

  defp guarded?(view),
    do: Enum.any?(view.__live__().lifecycle.mount, &match?(%{id: {SettingsAccess, _}}, &1))

  # The names in its `handle_event/3` clauses, `:any` for one that isn't a string.
  defp events(view) do
    {_ast, names} =
      view.module_info(:compile)[:source]
      |> File.read!()
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {:handle_event, _, [name, _params, _socket]} = node, names ->
          {node, [if(is_binary(name), do: name, else: :any) | names]}

        node, names ->
          {node, names}
      end)

    Enum.uniq(names)
  end

  test "a page without the guard has only the events listed here" do
    unguarded = for {view, _path} <- pages(), not guarded?(view), do: view

    assert Map.new(unguarded, &{&1, Enum.sort(events(&1))}) == @unguarded_events
    refute RetrievalNodeWeb.SettingsLive in unguarded
  end

  test "a route that isn't a page is listed here" do
    routes =
      for %{metadata: metadata} = route <- RetrievalNodeWeb.Router.__routes__(),
          not is_map_key(metadata, :phoenix_live_view),
          do: {route.verb, route.path}

    assert routes == @other_routes
  end

  # Their events don't pass through the page's hook.
  test "there are no LiveComponents" do
    {:ok, modules} = :application.get_key(:retrieval_node, :modules)

    assert Enum.filter(modules, fn module ->
             Code.ensure_loaded!(module)
             function_exported?(module, :__live__, 0) and module.__live__()[:kind] == :component
           end) == []
  end

  test "without the variable, every event of a guarded page is refused", %{conn: conn} do
    Application.delete_env(:retrieval_node, :settings_writable)

    for {view, path} <- pages(),
        guarded?(view),
        event <- ["unknown" | events(view)],
        is_binary(event) do
      {:ok, page, _html} = live(conn, path)
      assert has_element?(page, "#read-only", "SETTINGS_WRITABLE=true"), path

      render_hook(page, event, %{})

      assert has_element?(page, "#flash-error", "Settings are read-only"),
             "#{inspect(view)} ran #{event}"
    end
  end

  test "the events are really found" do
    assert "save_jira" in events(RetrievalNodeWeb.SettingsLive)
    assert "disconnect_jira" in events(RetrievalNodeWeb.SettingsLive)
  end

  test "only `true` makes the settings writable" do
    on_exit(fn -> Application.delete_env(:retrieval_node, :settings_writable) end)

    for value <- [nil, false, "true", :yes] do
      Application.put_env(:retrieval_node, :settings_writable, value)
      assert SettingsAccess.read_only?()
    end

    Application.put_env(:retrieval_node, :settings_writable, true)
    refute SettingsAccess.read_only?()
  end
end
