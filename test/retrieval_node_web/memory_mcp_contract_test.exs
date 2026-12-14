defmodule RetrievalNodeWeb.MemoryMCPContractTest do
  # The expected values are copied by hand from the Vagus contract
  # (agent-memory-hub/research/vagus-contract.md) so drift in either is caught.
  use RetrievalNodeWeb.ConnCase, async: false

  @expected %{
    "remember" => {
      "Store a memory for later recall: a fact, decision, lesson or observation. Use a short kind (e.g. fact, decision, lesson) and a scope to group it (a project, device or topic).",
      %{
        "type" => "object",
        "properties" => %{
          "kind" => %{"type" => "string"},
          "scope" => %{"type" => "string"},
          "text" => %{"type" => "string"},
          "refs" => %{
            "type" => "array",
            "maxItems" => 64,
            "description" => "Related ids, paths or URLs."
          }
        },
        "required" => ["kind", "text"]
      }
    },
    "recall" => {
      "Search stored memories by meaning and keywords; returns the best matches, newest first among equals.",
      %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string"},
          "scope" => %{"type" => "string"},
          "k" => %{"type" => "integer", "minimum" => 1, "maximum" => 100, "default" => 8}
        },
        "required" => ["query"]
      }
    },
    "journal" => {
      "Append an entry to a task's journal; a summary also marks the task finished.",
      %{
        "type" => "object",
        "properties" => %{
          "task" => %{"type" => "string"},
          "entry" => %{"type" => "string"},
          "summary" => %{"type" => "string"}
        },
        "required" => ["task", "entry"]
      }
    },
    "device_note" => {
      "Append a note to what is known about a device (by its id).",
      %{
        "type" => "object",
        "properties" => %{
          "device_id" => %{"type" => "string"},
          "text" => %{"type" => "string"}
        },
        "required" => ["device_id", "text"]
      }
    },
    "capture_register" => {
      "Record a captured file (a log, trace or image) by its path, with metadata.",
      %{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string"}, "meta" => %{"type" => "object"}},
        "required" => ["path"]
      }
    },
    "forget" => {
      "Hide a memory from recall, with the reason; optionally name the memory that replaces it. Nothing is deleted.",
      %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "integer"},
          "reason" => %{"type" => "string"},
          "replaced_by" => %{"type" => "integer"}
        },
        "required" => ["id", "reason"]
      }
    }
  }

  defp params("initialize"),
    do: %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{},
      "clientInfo" => %{"name" => "t", "version" => "1"}
    }

  defp params(_), do: %{}

  test "advertised descriptions and input schemas equal the contract's", %{conn: conn} do
    post = fn method, headers ->
      conn =
        Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("accept", "application/json")
        |> post(
          "/memory/mcp",
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => method,
            "params" => params(method)
          })
        )

      {200, resp_headers, body} = Plug.Test.sent_resp(conn)
      {resp_headers, Jason.decode!(body)}
    end

    {init_headers, _} = post.("initialize", [])
    {_, session} = List.keyfind(init_headers, "mcp-session-id", 0)
    {_, %{"result" => %{"tools" => tools}}} = post.("tools/list", [{"mcp-session-id", session}])

    advertised = Map.new(tools, &{&1["name"], {&1["description"], &1["inputSchema"]}})
    assert advertised == @expected
  end
end
