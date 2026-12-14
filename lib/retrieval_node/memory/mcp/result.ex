defmodule RetrievalNode.Memory.MCP.Result do
  @moduledoc """
  The Vagus result envelope: a success is the value JSON-encoded as the text
  content; a failure is `{"error":"<reason>"}` as text with `isError: true`.
  """
  alias Anubis.Server.Response

  @spec render({:ok, term()} | {:error, term()}) :: Response.t()
  def render({:ok, value}), do: Response.text(Response.tool(), Jason.encode!(value))

  def render({:error, reason}) do
    Response.error(Response.tool(), Jason.encode!(%{error: reason_text(reason)}))
  end

  defp reason_text({:invalid_argument, name}), do: "invalid_argument: " <> name
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
end
