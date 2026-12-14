defmodule RetrievalNode.Memory.MCP.Tools.Remember do
  @moduledoc "The `remember` tool; see `RetrievalNode.Memory.remember/2`."
  use RetrievalNode.Memory.MCP.Tool,
    description:
      "Store a memory for later recall: a fact, decision, lesson or observation. Use a short kind (e.g. fact, decision, lesson) and a scope to group it (a project, device or topic).",
    schema: %{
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

  @impl RetrievalNode.Memory.MCP.Tool
  def call(caller, args), do: RetrievalNode.Memory.remember(caller, args)
end
