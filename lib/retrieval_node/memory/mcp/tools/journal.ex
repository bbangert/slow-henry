defmodule RetrievalNode.Memory.MCP.Tools.Journal do
  @moduledoc "The `journal` tool; see `RetrievalNode.Memory.journal/2`."
  use RetrievalNode.Memory.MCP.Tool,
    description: "Append an entry to a task's journal; a summary also marks the task finished.",
    schema: %{
      "type" => "object",
      "properties" => %{
        "task" => %{"type" => "string"},
        "entry" => %{"type" => "string"},
        "summary" => %{"type" => "string"}
      },
      "required" => ["task", "entry"]
    }

  @impl RetrievalNode.Memory.MCP.Tool
  def call(caller, args), do: RetrievalNode.Memory.journal(caller, args)
end
