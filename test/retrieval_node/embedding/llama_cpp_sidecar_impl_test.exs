defmodule RetrievalNode.Embedding.LlamaCppSidecarImplTest do
  # Mutates the module's Application env.
  use ExUnit.Case, async: false

  alias RetrievalNode.Embedding.LlamaCppSidecarImpl, as: Impl
  alias RetrievalNode.Embedding.{Rejected, Unavailable}

  @stub __MODULE__.Stub

  setup do
    original = Application.get_env(:retrieval_node, Impl)

    put_config([])

    on_exit(fn ->
      if original,
        do: Application.put_env(:retrieval_node, Impl, original),
        else: Application.delete_env(:retrieval_node, Impl)
    end)

    :ok
  end

  defp put_config(extra) do
    Application.put_env(
      :retrieval_node,
      Impl,
      Keyword.merge(
        [
          endpoint: "http://llama.test",
          token_limit: 10,
          req_options: [plug: {Req.Test, @stub}, retry: false]
        ],
        extra
      )
    )
  end

  # One-hot 768-dim vector with a junk tail, so truncation + renormalisation
  # must yield a clean one-hot of length 384.
  defp one_hot(position, scale \\ 3.0) do
    for(i <- 0..383, do: if(i == position, do: scale, else: 0.0)) ++ List.duplicate(50.0, 384)
  end

  # Echoes each input as a one-hot at its marker ("t12" -> 12, else its position
  # in the request), returned in REVERSED order so the client must sort by index.
  defp serve_embeddings(conn) do
    parent = conn.private.test_pid
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    %{"input" => inputs} = Jason.decode!(raw)
    send(parent, {:embeddings_request, inputs})

    data =
      inputs
      |> Enum.with_index()
      |> Enum.map(fn
        {"t" <> n, i} -> %{"index" => i, "embedding" => one_hot(String.to_integer(n))}
        {_other, i} -> %{"index" => i, "embedding" => one_hot(i)}
      end)
      |> Enum.reverse()

    Req.Test.json(conn, %{"data" => data})
  end

  defp stub_server(tokenize_fun \\ fn _ -> flunk("unexpected /tokenize") end) do
    parent = self()

    Req.Test.stub(@stub, fn conn ->
      conn = Plug.Conn.put_private(conn, :test_pid, parent)

      case conn.request_path do
        "/v1/embeddings" ->
          serve_embeddings(conn)

        "/tokenize" ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          %{"content" => content, "add_special" => true} = Jason.decode!(raw)
          send(parent, {:tokenize_request, content})
          Req.Test.json(conn, %{"tokens" => tokenize_fun.(content)})
      end
    end)
  end

  defp unit_norm?(vec), do: abs(:math.sqrt(Enum.reduce(vec, 0.0, &(&1 * &1 + &2))) - 1.0) < 1.0e-9

  test "dimensions/0 is 384" do
    assert Impl.dimensions() == 384
  end

  test "empty list returns [] without any HTTP call" do
    # No stub registered: any request would fail the test.
    assert Impl.embed_batch([]) == []
  end

  test "orders results by index, truncates to 384 dims and renormalises" do
    stub_server()

    vectors = Impl.embed_batch(["t3", "t1", "t2"])

    assert length(vectors) == 3
    assert Enum.all?(vectors, &(length(&1) == 384))
    assert Enum.all?(vectors, &unit_norm?/1)

    assert [3, 1, 2] ==
             Enum.map(vectors, fn v -> Enum.find_index(v, &(&1 > 0.5)) end)
  end

  test "embed/1 is a batch of one" do
    stub_server()
    vec = Impl.embed("t7")
    assert length(vec) == 384
    assert Enum.at(vec, 7) == 1.0
  end

  test "splits into batches of batch_size, preserving order" do
    put_config(batch_size: 64)
    stub_server()

    texts = for i <- 0..149, do: "t#{i}"
    vectors = Impl.embed_batch(texts)

    sizes =
      for _ <- 1..3 do
        assert_receive {:embeddings_request, inputs}
        length(inputs)
      end

    assert sizes == [64, 64, 22]
    refute_receive {:embeddings_request, _}, 50
    assert Enum.map(vectors, fn v -> Enum.find_index(v, &(&1 > 0.5)) end) == Enum.to_list(0..149)
  end

  test "an all-zero vector stays zeros, never NaN" do
    Req.Test.stub(@stub, fn conn ->
      Req.Test.json(conn, %{"data" => [%{"index" => 0, "embedding" => List.duplicate(0, 768)}]})
    end)

    assert [vec] = Impl.embed_batch(["x"])
    assert length(vec) == 384
    assert Enum.all?(vec, &(&1 == 0.0))
  end

  describe "token-limit truncation (token_limit: 10)" do
    test "short text is sent as a string with no /tokenize call" do
      stub_server()
      Impl.embed_batch(["12345678"])
      assert_receive {:embeddings_request, ["12345678"]}
      refute_receive {:tokenize_request, _}, 50
    end

    test "long text within the token limit is sent as a string" do
      stub_server(fn _ -> [101 | Enum.to_list(1..8)] ++ [102] end)
      Impl.embed_batch(["a longer text"])
      assert_receive {:tokenize_request, "a longer text"}
      assert_receive {:embeddings_request, ["a longer text"]}
    end

    test "text over the limit is sent as exactly `limit` tokens ending in SEP" do
      stub_server(fn _ -> [101 | Enum.to_list(1..18)] ++ [102] end)
      Impl.embed_batch(["short", "a much longer text", "wee"])

      assert_receive {:embeddings_request, ["short", tokens, "wee"]}
      assert tokens == [101 | Enum.to_list(1..8)] ++ [102]
      assert length(tokens) == 10
    end
  end

  describe "failures raise Unavailable" do
    test "HTTP 500" do
      Req.Test.stub(@stub, fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})
      end)

      assert_raise Unavailable, ~r/HTTP 500/, fn -> Impl.embed_batch(["x"]) end
    end

    test "transport error" do
      Req.Test.stub(@stub, &Req.Test.transport_error(&1, :econnrefused))

      assert_raise Unavailable, ~r/connection refused/, fn -> Impl.embed_batch(["x"]) end
    end

    test "wrong vector count" do
      Req.Test.stub(@stub, fn conn ->
        Req.Test.json(conn, %{"data" => []})
      end)

      assert_raise Unavailable, ~r/expected 2 vectors/, fn -> Impl.embed_batch(["a", "b"]) end
    end

    test "vector shorter than 384" do
      Req.Test.stub(@stub, fn conn ->
        Req.Test.json(conn, %{"data" => [%{"index" => 0, "embedding" => [0.1, 0.2]}]})
      end)

      assert_raise Unavailable, ~r/2 dims/, fn -> Impl.embed_batch(["a"]) end
    end

    test "malformed body" do
      Req.Test.stub(@stub, &Req.Test.json(&1, %{"nope" => true}))
      assert_raise Unavailable, ~r/malformed/, fn -> Impl.embed_batch(["a"]) end
    end

    test "tokenize failure while nothing else answers either" do
      Req.Test.stub(@stub, fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{})
      end)

      assert_raise Unavailable, ~r/tokenize/, fn -> Impl.embed_batch(["a text that is long"]) end
    end

    test "missing endpoint" do
      put_config(endpoint: nil)
      assert_raise Unavailable, ~r/not configured/, fn -> Impl.embed_batch(["a"]) end
    end
  end

  describe "a bad response while the backend still serves a control request raises Rejected" do
    # Answers the control request ("ping") normally and fails everything else
    # the way `respond` says.
    defp stub_serving_except(respond) do
      Req.Test.stub(@stub, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        case {conn.request_path, Jason.decode!(raw)} do
          {"/v1/embeddings", %{"input" => ["ping"]}} ->
            Req.Test.json(conn, %{"data" => [%{"index" => 0, "embedding" => one_hot(0)}]})

          _ ->
            respond.(conn)
        end
      end)
    end

    test "HTTP 400 for this input (llama-server's oversized-input answer)" do
      stub_serving_except(fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => %{"type" => "exceed_context_size_error"}})
      end)

      assert_raise Rejected, ~r/rejected the input.*HTTP 400/, fn -> Impl.embed_batch(["x"]) end
    end

    test "HTTP 500 for this input" do
      stub_serving_except(fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "too large"})
      end)

      assert_raise Rejected, ~r/HTTP 500/, fn -> Impl.embed_batch(["x"]) end
    end

    test "/tokenize refuses this text" do
      stub_serving_except(fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{})
      end)

      assert_raise Rejected, ~r/tokenize/, fn -> Impl.embed_batch(["a text that is long"]) end
    end

    test "HTTP 4xx for every request, the control included, is an outage" do
      Req.Test.stub(@stub, fn conn ->
        conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "unauthorized"})
      end)

      assert_raise Unavailable, ~r/HTTP 401/, fn -> Impl.embed_batch(["x"]) end
    end
  end

  test "probe/1 reports ok and error without raising" do
    stub_server()
    assert Impl.probe(500) == :ok

    Req.Test.stub(@stub, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, message} = Impl.probe(500)
    assert message =~ "connection refused"
  end

  # Req's :receive_timeout does not cover connection establishment or pool
  # checkout, so the deadline must hold for a request that never completes at
  # all. The stub blocks far past the deadline (the plug adapter enforces no
  # timeout of its own), standing in for a stalled connection.
  test "probe/1 returns within its deadline when the request stalls" do
    parent = self()

    Req.Test.stub(@stub, fn conn ->
      send(parent, {:stalled, self()})
      Process.sleep(:infinity)
      conn
    end)

    {elapsed_us, result} = :timer.tc(fn -> Impl.probe(100) end)

    assert {:error, reason} = result
    assert reason =~ "did not answer within 100 ms"
    assert elapsed_us < 1_000_000

    assert_received {:stalled, pid}
    refute Process.alive?(pid)
  end
end
