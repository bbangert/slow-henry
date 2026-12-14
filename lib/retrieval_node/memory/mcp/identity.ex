defmodule RetrievalNode.Memory.MCP.Identity do
  @moduledoc """
  Who is calling, from the request headers only (never tool arguments).

  `x-vagus-board` is required; `x-vagus-task` is optional and falls back to
  `peer:<remote ip>`, as Vagus attributes anonymous callers. Both go through
  `RetrievalNode.Memory.Caller.new/2` for the name limits and secret check.
  """
  alias Anubis.Server.Frame
  alias RetrievalNode.Memory.Caller

  @spec caller(Frame.t()) :: {:ok, Caller.t()} | {:error, term()}
  def caller(%Frame{context: context}) do
    with {:ok, board} <- board(context.headers) do
      Caller.new(board, task(context.headers, context.remote_ip))
    end
  end

  defp board(headers) do
    case present(headers, "x-vagus-board") do
      nil -> {:error, :missing_board}
      board -> {:ok, board}
    end
  end

  defp task(headers, remote_ip) do
    present(headers, "x-vagus-task") || peer(remote_ip)
  end

  defp present(headers, name) do
    case Map.get(headers, name) do
      value when is_binary(value) -> if String.trim(value) == "", do: nil, else: value
      _ -> nil
    end
  end

  defp peer(nil), do: nil
  defp peer(ip), do: "peer:" <> to_string(:inet.ntoa(ip))
end
