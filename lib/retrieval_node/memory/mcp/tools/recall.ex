defmodule RetrievalNode.Memory.MCP.Tools.Recall do
  @moduledoc "The `recall` tool; see `RetrievalNode.Memory.recall/1`. Reads need no caller, only an attributable request."
  use RetrievalNode.Memory.MCP.Tool,
    description:
      "Search stored memories by meaning and keywords; returns the best matches, newest first among equals.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "query" => %{"type" => "string"},
        "scope" => %{"type" => "string"},
        "k" => %{"type" => "integer", "minimum" => 1, "maximum" => 100, "default" => 8}
      },
      "required" => ["query"]
    }

  @wire_fields ~w(id kind scope text created_at source_task score)a

  # `Memory.recall/1` also returns each row's board; the Vagus wire shape has no such field.
  @impl RetrievalNode.Memory.MCP.Tool
  def call(_caller, args) do
    with {:ok, rows} <- RetrievalNode.Memory.recall(args) do
      {:ok, Enum.map(rows, &Map.take(&1, @wire_fields))}
    end
  end
end
