defmodule RetrievalNode.Memory.MCP.Server do
  @moduledoc """
  The `vagus-memory` MCP server: the six agent-memory tools over
  `streamable_http`, mounted at `/memory/mcp` (see `RetrievalNodeWeb.MCPPlug`).
  Callers are identified by headers; see `RetrievalNode.Memory.MCP.Identity`.
  """
  use Anubis.Server,
    name: "vagus-memory",
    version: "0.1.0",
    capabilities: [:tools]

  alias RetrievalNode.Memory.MCP.Tools

  component(Tools.Remember)
  component(Tools.Recall)
  component(Tools.Journal)
  component(Tools.DeviceNote)
  component(Tools.CaptureRegister)
  component(Tools.Forget)

  @impl true
  def init(_client_info, frame), do: {:ok, frame}
end
