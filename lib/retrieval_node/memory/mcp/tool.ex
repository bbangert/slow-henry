defmodule RetrievalNode.Memory.MCP.Tool do
  @moduledoc """
  Shared shape of the six memory tools. A tool module declares its contract
  `description` and raw JSON `schema`, and implements `c:call/2`.

  Tools are hand-rolled Anubis components rather than `schema do` ones: the
  contract's input schemas are served verbatim, and arguments reach `Memory`
  untouched (string-keyed, unvalidated) because the store enforces the limits.
  Every call resolves its caller from the headers here, before the tool runs.
  """
  alias Anubis.Server.Frame
  alias RetrievalNode.Memory.Caller
  alias RetrievalNode.Memory.MCP.{Identity, Result}

  @callback call(Caller.t(), map()) :: {:ok, term()} | {:error, term()}

  defmacro __using__(opts) do
    description = Keyword.fetch!(opts, :description)
    schema = Keyword.fetch!(opts, :schema)

    quote do
      @behaviour Anubis.Server.Component.Tool
      @behaviour RetrievalNode.Memory.MCP.Tool

      @doc false
      def __mcp_component_type__, do: :tool

      @impl Anubis.Server.Component.Tool
      def description, do: unquote(description)
      @impl Anubis.Server.Component.Tool
      def input_schema, do: unquote(schema)

      # Without a validator Anubis replaces the arguments with an empty map.
      @doc false
      def mcp_schema(params), do: {:ok, params}

      @impl Anubis.Server.Component.Tool
      def execute(params, frame), do: RetrievalNode.Memory.MCP.Tool.run(__MODULE__, params, frame)
    end
  end

  @doc false
  @spec run(module(), term(), Frame.t()) :: {:reply, Anubis.Server.Response.t(), Frame.t()}
  def run(tool, params, frame) do
    result =
      with {:ok, caller} <- Identity.caller(frame),
           {:ok, args} <- arguments(params) do
        tool.call(caller, args)
      end

    {:reply, Result.render(result), frame}
  end

  defp arguments(params) when is_map(params), do: {:ok, params}
  defp arguments(_), do: {:error, {:invalid_argument, "arguments"}}
end
