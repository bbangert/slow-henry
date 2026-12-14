defmodule RetrievalNode.Memory.MCP.Tools.DeviceNote do
  @moduledoc "The `device_note` tool; see `RetrievalNode.Memory.device_note/2`."
  use RetrievalNode.Memory.MCP.Tool,
    description: "Append a note to what is known about a device (by its id).",
    schema: %{
      "type" => "object",
      "properties" => %{
        "device_id" => %{"type" => "string"},
        "text" => %{"type" => "string"}
      },
      "required" => ["device_id", "text"]
    }

  @impl RetrievalNode.Memory.MCP.Tool
  def call(caller, args), do: RetrievalNode.Memory.device_note(caller, args)
end
