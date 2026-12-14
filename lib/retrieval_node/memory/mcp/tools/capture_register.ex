defmodule RetrievalNode.Memory.MCP.Tools.CaptureRegister do
  @moduledoc "The `capture_register` tool; see `RetrievalNode.Memory.capture_register/2`."
  use RetrievalNode.Memory.MCP.Tool,
    description: "Record a captured file (a log, trace or image) by its path, with metadata.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string"},
        "meta" => %{"type" => "object"}
      },
      "required" => ["path"]
    }

  @impl RetrievalNode.Memory.MCP.Tool
  def call(caller, args), do: RetrievalNode.Memory.capture_register(caller, args)
end
