defmodule RetrievalNodeWeb.HealthControllerTest do
  # Mutates global Application env (:embedding_serving_start,
  # :reranking_serving_start) in the 503 tests, so this file must run
  # async: false to avoid racing other test processes that read the same
  # keys.
  use RetrievalNodeWeb.ConnCase, async: false

  alias RetrievalNode.Embedding.Serving, as: EmbeddingServing
  alias RetrievalNode.Reranking.Serving, as: RerankingServing

  describe "GET /healthz — all config-disabled subsystems skipped, DB real" do
    test "200 with every gate ok or skipped", %{conn: conn} do
      conn = get(conn, ~p"/healthz")

      assert %{
               "status" => "ok",
               "checks" => %{
                 "grammar_cache" => %{"status" => "skipped"},
                 "nx_backend" => %{"status" => "skipped"},
                 "embedding_warm" => %{"status" => "skipped"},
                 "reranking_warm" => %{"status" => "skipped"},
                 "db" => %{"status" => "ok"}
               }
             } = json_response(conn, 200)
    end
  end

  describe "GET /healthz — a real failing gate" do
    setup do
      original = Application.get_env(:retrieval_node, :embedding_serving_start, false)
      Application.put_env(:retrieval_node, :embedding_serving_start, true)
      EmbeddingServing.reset_ready()

      on_exit(fn ->
        Application.put_env(:retrieval_node, :embedding_serving_start, original)
        EmbeddingServing.reset_ready()
      end)

      :ok
    end

    test "503 with embedding_warm failed (serving never started in test)", %{conn: conn} do
      conn = get(conn, ~p"/healthz")

      assert %{
               "status" => "error",
               "checks" => %{
                 "embedding_warm" => %{"status" => "error", "detail" => %{"ready" => false}}
               }
             } = json_response(conn, 503)
    end
  end

  describe "GET /healthz — reranking_warm mirrors the embedding_warm gate" do
    setup do
      original = Application.get_env(:retrieval_node, :reranking_serving_start, false)
      Application.put_env(:retrieval_node, :reranking_serving_start, true)
      RerankingServing.reset_ready()

      on_exit(fn ->
        Application.put_env(:retrieval_node, :reranking_serving_start, original)
        RerankingServing.reset_ready()
      end)

      :ok
    end

    test "503 with reranking_warm failed (serving never started in test)", %{conn: conn} do
      conn = get(conn, ~p"/healthz")

      assert %{
               "status" => "error",
               "checks" => %{
                 "reranking_warm" => %{"status" => "error", "detail" => %{"ready" => false}}
               }
             } = json_response(conn, 503)
    end
  end

  describe "GET /healthz — grammar_cache gate mirrors Chunking.impl/0, not a raw config lookup" do
    alias RetrievalNode.Chunking.{FakeGrammarPack, Grammars}

    setup do
      # Simulate a host where :chunking_impl was never set — Chunking.impl/0
      # then falls back to TreeSitterImpl, so grammar_cache must actually run
      # (not report "skipped" the way a bare Application.get_env/2 with no
      # default would).
      original_chunking_impl = Application.get_env(:retrieval_node, :chunking_impl)
      Application.delete_env(:retrieval_node, :chunking_impl)
      Application.put_env(:retrieval_node, :grammar_pack_mod, FakeGrammarPack)
      Application.put_env(:retrieval_node, :fake_downloaded_languages, Grammars.required())

      on_exit(fn ->
        Application.put_env(:retrieval_node, :chunking_impl, original_chunking_impl)
        Application.delete_env(:retrieval_node, :grammar_pack_mod)
        Application.delete_env(:retrieval_node, :fake_downloaded_languages)
      end)

      :ok
    end

    test "grammar_cache runs (not skipped) when :chunking_impl is unset", %{conn: conn} do
      conn = get(conn, ~p"/healthz")

      assert %{"checks" => %{"grammar_cache" => %{"status" => "ok"}}} =
               json_response(conn, 200)
    end
  end

  describe "GET /healthz — embedding_warm with the llama.cpp sidecar" do
    alias RetrievalNode.Embedding.Health
    alias RetrievalNode.Embedding.LlamaCppSidecarImpl, as: Sidecar

    @stub RetrievalNodeWeb.HealthControllerTest.SidecarStub

    setup do
      originals = %{
        impl: Application.get_env(:retrieval_node, :embedding_impl),
        sidecar: Application.get_env(:retrieval_node, Sidecar)
      }

      Application.put_env(:retrieval_node, :embedding_impl, Sidecar)

      Application.put_env(:retrieval_node, Sidecar,
        endpoint: "http://llama.test",
        req_options: [plug: {Req.Test, @stub}, retry: false]
      )

      Health.reset()

      on_exit(fn ->
        Application.put_env(:retrieval_node, :embedding_impl, originals.impl)

        if originals.sidecar,
          do: Application.put_env(:retrieval_node, Sidecar, originals.sidecar),
          else: Application.delete_env(:retrieval_node, Sidecar)

        Health.reset()
      end)

      :ok
    end

    test "200 and ok when the server answers; result is cached", %{conn: conn} do
      parent = self()

      Req.Test.stub(@stub, fn conn ->
        send(parent, :probed)

        Req.Test.json(conn, %{
          "data" => [%{"index" => 0, "embedding" => List.duplicate(0.1, 768)}]
        })
      end)

      assert %{"checks" => %{"embedding_warm" => %{"status" => "ok"}}} =
               conn |> get(~p"/healthz") |> json_response(200)

      assert_received :probed

      assert %{"checks" => %{"embedding_warm" => %{"status" => "ok"}}} =
               conn |> get(~p"/healthz") |> json_response(200)

      refute_received :probed
    end

    test "503 with a short reason when the server is down", %{conn: conn} do
      Req.Test.stub(@stub, &Req.Test.transport_error(&1, :econnrefused))

      assert %{
               "status" => "error",
               "checks" => %{"embedding_warm" => %{"status" => "error", "detail" => detail}}
             } = conn |> get(~p"/healthz") |> json_response(503)

      assert detail["reason"] =~ "connection refused"
    end
  end
end
