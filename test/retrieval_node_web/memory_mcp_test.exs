defmodule RetrievalNodeWeb.MemoryMCPTest do
  # async: false — the Anubis session process runs the tools, so the SQL sandbox
  # must be shared.
  use RetrievalNodeWeb.ConnCase, async: false

  alias RetrievalNode.Memory.{Device, Entry}
  alias RetrievalNode.Repo

  @secret "AKIA1234567890ABCDEF"
  @board %{"x-vagus-board" => "board-a"}

  @init %{
    "protocolVersion" => "2025-06-18",
    "capabilities" => %{},
    "clientInfo" => %{"name" => "test", "version" => "1"}
  }

  # The Anubis transport answers through the adapter, not the returned conn, so the
  # response is read back with `Plug.Test.sent_resp/1`.
  defp post_rpc(path, method, params, headers, ip) do
    conn =
      Enum.reduce(headers, %{build_conn() | remote_ip: ip}, fn {k, v}, c ->
        put_req_header(c, k, v)
      end)

    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> post(path, Jason.encode!(body))

    {status, resp_headers, resp_body} = Plug.Test.sent_resp(conn)
    {status, resp_headers, Jason.decode!(resp_body)}
  end

  defp rpc(path, method, params, headers \\ %{}, ip \\ {127, 0, 0, 1}) do
    if method == "initialize" do
      {status, _, body} = post_rpc(path, method, params, headers, ip)
      {status, body}
    else
      {200, init_headers, _} = post_rpc(path, "initialize", @init, headers, ip)
      {_, session} = List.keyfind(init_headers, "mcp-session-id", 0)

      {status, _, body} =
        post_rpc(path, method, params, Map.put(headers, "mcp-session-id", session), ip)

      {status, body}
    end
  end

  defp tools(path \\ "/memory/mcp") do
    {200, %{"result" => %{"tools" => tools}}} = rpc(path, "tools/list", %{})
    tools
  end

  # The raw JSON-RPC `result` object of a tools/call.
  defp call_result(tool, args, headers \\ @board, ip \\ {127, 0, 0, 1}) do
    {200, %{"result" => result}} =
      rpc("/memory/mcp", "tools/call", %{"name" => tool, "arguments" => args}, headers, ip)

    result
  end

  defp ok(tool, args, headers \\ @board) do
    assert %{"isError" => false, "content" => [%{"type" => "text", "text" => text}]} =
             call_result(tool, args, headers)

    Jason.decode!(text)
  end

  defp error(tool, args, headers \\ @board) do
    assert %{"isError" => true, "content" => [%{"type" => "text", "text" => text}]} =
             call_result(tool, args, headers)

    assert %{"error" => reason} = Jason.decode!(text)
    reason
  end

  @ts ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z\z/

  describe "remember" do
    test "stores and returns id, created_at, embedded" do
      assert %{"id" => id, "created_at" => at, "embedded" => false} =
               ok("remember", %{"kind" => "fact", "text" => "the rig runs hot", "refs" => ["a"]})

      assert at =~ @ts
      assert %Entry{text: "the rig runs hot", board: "board-a"} = Repo.get!(Entry, id)
    end

    test "error shapes" do
      assert error("remember", %{"kind" => "fact"}) == "invalid_argument: text"
      assert error("remember", %{"kind" => "", "text" => "x"}) == "invalid"
      assert error("remember", %{"kind" => "tombstone", "text" => "x"}) == "reserved_kind"

      assert error("remember", %{"kind" => "fact", "text" => String.duplicate("a", 65_537)}) ==
               "too_large"

      assert error("remember", %{"kind" => "fact", "scope" => @secret, "text" => "x"}) ==
               "secret_rejected"
    end
  end

  describe "recall" do
    test "returns matches with the contract's fields" do
      ok("remember", %{"kind" => "fact", "scope" => "rig", "text" => "gearbox overheating"})

      assert [row] = ok("recall", %{"query" => "gearbox", "scope" => "rig", "k" => 3})
      assert %{"kind" => "fact", "scope" => "rig", "text" => "gearbox overheating"} = row
      assert row["created_at"] =~ @ts
      assert is_float(row["score"])

      assert Map.keys(row) |> Enum.sort() ==
               ~w(created_at id kind scope score source_task text)
    end

    test "error shapes" do
      assert error("recall", %{"query" => "  "}) == "invalid"
      assert error("recall", %{}) == "invalid_argument: query"
      assert error("recall", %{"query" => "x", "k" => 0}) == "invalid"
      assert error("recall", %{"query" => String.duplicate("a", 65_537)}) == "too_large"
    end
  end

  describe "journal" do
    test "appends and returns id, task_id, at" do
      assert %{"id" => _, "task_id" => _, "at" => at} =
               ok("journal", %{"task" => "t1", "entry" => "started", "summary" => "done"})

      assert at =~ @ts
    end

    test "error shapes" do
      assert error("journal", %{"task" => "t"}) == "invalid_argument: entry"

      assert error("journal", %{"task" => String.duplicate("t", 257), "entry" => "e"}) ==
               "too_large"

      assert error("journal", %{"task" => @secret, "entry" => "e"}) == "secret_rejected"
    end
  end

  describe "device_note" do
    test "appends and returns the device id and updated_at" do
      assert %{"id" => "dev-1", "updated_at" => at} =
               ok("device_note", %{"device_id" => "dev-1", "text" => "a"})

      assert at =~ @ts
      assert %{"id" => "dev-1"} = ok("device_note", %{"device_id" => "dev-1", "text" => "b"})
      assert Repo.get_by!(Device, board: "board-a", id: "dev-1").notes == "a\nb"
    end

    test "error shapes" do
      assert error("device_note", %{"device_id" => "d"}) == "invalid_argument: text"

      assert error("device_note", %{"device_id" => "d", "text" => String.duplicate("a", 65_537)}) ==
               "too_large"

      assert error("device_note", %{"device_id" => @secret, "text" => "x"}) == "secret_rejected"
    end
  end

  describe "capture_register" do
    test "registers and returns id and created_at" do
      assert %{"id" => _, "created_at" => at} =
               ok("capture_register", %{"path" => "/tmp/a.log", "meta" => %{"k" => 1}})

      assert at =~ @ts
    end

    test "error shapes" do
      assert error("capture_register", %{}) == "invalid_argument: path"
      assert error("capture_register", %{"path" => String.duplicate("a", 4097)}) == "too_large"
      assert error("capture_register", %{"path" => @secret}) == "secret_rejected"

      assert error("capture_register", %{"path" => "/a", "meta" => "x"}) ==
               "invalid_argument: meta"
    end
  end

  describe "forget" do
    test "hides a memory and returns the tombstone" do
      %{"id" => id} = ok("remember", %{"kind" => "fact", "text" => "stale"})

      assert %{"id" => ^id, "tombstone" => tomb, "superseded_by" => tomb} =
               ok("forget", %{"id" => id, "reason" => "wrong"})

      assert ok("recall", %{"query" => "stale"}) == []
    end

    test "error shapes" do
      assert error("forget", %{"id" => 999_999, "reason" => "r"}) == "not_found"
      assert error("forget", %{"reason" => "r"}) == "invalid_argument: id"

      assert error("forget", %{"id" => 1, "reason" => String.duplicate("a", 65_537)}) ==
               "too_large"

      assert error("forget", %{"id" => 1, "reason" => "r", "replaced_by" => 1}) == "invalid"
    end
  end

  describe "identity" do
    @valid %{
      "remember" => %{"kind" => "fact", "text" => "x"},
      "recall" => %{"query" => "x"},
      "journal" => %{"task" => "t", "entry" => "e"},
      "device_note" => %{"device_id" => "d", "text" => "x"},
      "capture_register" => %{"path" => "/a"},
      "forget" => %{"id" => 1, "reason" => "r"}
    }

    for tool <- ~w(remember recall journal device_note capture_register forget) do
      test "#{tool} without x-vagus-board is rejected" do
        args = Map.fetch!(@valid, unquote(tool))

        for headers <- [%{}, %{"x-vagus-board" => "   "}, %{"x-vagus-task" => "t"}] do
          assert error(unquote(tool), args, headers) == "missing_board"
        end
      end
    end

    test "an over-long board is rejected" do
      headers = %{"x-vagus-board" => String.duplicate("b", 257)}
      assert error("remember", @valid["remember"], headers) == "too_large"
    end

    test "the task header attributes writes" do
      headers = Map.put(@board, "x-vagus-task", "worker-7")
      %{"id" => id} = ok("remember", @valid["remember"], headers)
      assert Repo.get!(Entry, id).source_task == "worker-7"
    end

    test "without a task header the peer ip is the task" do
      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call_result("remember", @valid["remember"], @board, {10, 1, 2, 3})

      assert Repo.get!(Entry, Jason.decode!(text)["id"]).source_task == "peer:10.1.2.3"
    end

    test "identity is never read from arguments" do
      %{"id" => id} =
        ok(
          "remember",
          Map.merge(@valid["remember"], %{"board" => "evil", "source_task" => "evil"})
        )

      assert %Entry{board: "board-a", source_task: "peer:127.0.0.1"} = Repo.get!(Entry, id)
    end
  end

  describe "wire shapes" do
    test "success and error are text content with isError" do
      assert %{"isError" => false, "content" => [%{"type" => "text", "text" => text}]} =
               call_result("remember", %{"kind" => "fact", "text" => "x"})

      assert %{"id" => _, "created_at" => _, "embedded" => false} = Jason.decode!(text)

      assert %{
               "isError" => true,
               "content" => [%{"type" => "text", "text" => ~s({"error":"not_found"})}]
             } = call_result("forget", %{"id" => 999_999, "reason" => "r"})
    end
  end

  describe "mounting" do
    test "/memory/mcp lists exactly the six memory tools and /mcp the seven code tools" do
      assert tools() |> Enum.map(& &1["name"]) |> Enum.sort() ==
               ~w(capture_register device_note forget journal recall remember)

      assert tools("/mcp") |> Enum.map(& &1["name"]) |> Enum.sort() ==
               ~w(get_document get_file grep list_releases list_repos related_code semantic_search)
    end

    test "get_document takes an id alone over /mcp, and needs one" do
      call = fn args ->
        rpc("/mcp", "tools/call", %{"name" => "get_document", "arguments" => args})
      end

      assert {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
               call.(%{"id" => "PROJ-1"})

      assert text =~ "document not found"
      assert {_status, %{"error" => %{"message" => _}}} = call.(%{"repo" => "x"})
    end

    test "list_releases takes numbers over /mcp, and needs only a repo" do
      tool = Enum.find(tools("/mcp"), &(&1["name"] == "list_releases"))
      assert %{"required" => ["repo"], "properties" => properties} = tool["inputSchema"]
      assert properties |> Map.keys() |> Enum.sort() == ~w(limit pr repo)

      call = fn args ->
        rpc("/mcp", "tools/call", %{"name" => "list_releases", "arguments" => args})
      end

      for args <- [%{}, %{"pr" => 12, "limit" => 5}] do
        assert {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
                 call.(Map.put(args, "repo", "acme/none"))

        assert text =~ "repo not found"
      end

      assert {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
               call.(%{"repo" => "acme/none", "pr" => 0})

      assert text =~ "pr must be"
    end

    test "GET /memory/mcp is 405" do
      conn = get(build_conn(), "/memory/mcp")
      assert conn.status == 405
      assert get_resp_header(conn, "allow") == ["POST, DELETE"]
    end

    test "the server identifies itself as vagus-memory" do
      {200, %{"result" => %{"serverInfo" => %{"name" => "vagus-memory"}}}} =
        rpc("/memory/mcp", "initialize", @init)
    end
  end
end
