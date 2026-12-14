defmodule RetrievalNode.Memory.MCP.Tools.Forget do
  @moduledoc "The `forget` tool; see `RetrievalNode.Memory.forget/2`."
  use RetrievalNode.Memory.MCP.Tool,
    description:
      "Hide a memory from recall, with the reason; optionally name the memory that replaces it. Nothing is deleted.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "integer"},
        "reason" => %{"type" => "string"},
        "replaced_by" => %{"type" => "integer"}
      },
      "required" => ["id", "reason"]
    }

  @impl RetrievalNode.Memory.MCP.Tool
  def call(caller, args), do: RetrievalNode.Memory.forget(caller, args)
end
