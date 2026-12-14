defmodule RetrievalNodeWeb.MCPPlug do
  @moduledoc """
  Mounts an Anubis `streamable_http` transport at the `:path` option (one plug
  per server: `/mcp` for the code tools, `/memory/mcp` for the memory tools).

  The Anubis plug does not filter by path (it handles whatever request reaches it),
  and it reads the raw request body itself — so it must run *before* the endpoint's
  `Plug.Parsers` consumes the JSON body. This thin wrapper delegates to it only for
  requests under its path and passes everything else straight through to the rest of the
  pipeline (Parsers → Router).

  `GET` on the path (the optional standalone server→client SSE stream) is answered with
  405, which the Streamable HTTP spec defines as "this server offers no SSE stream
  here". Our server never sends unsolicited messages — POST responses stream on
  their own connection — and Anubis keeps one GET stream per session, closing the
  old one when another arrives. A client holding two GET streams on one session
  therefore ping-pongs them forever (~17 reconnects/s, 26M requests in 18 days).
  """
  @behaviour Plug

  import Plug.Conn

  alias Anubis.Server.Transport.StreamableHTTP.Plug, as: Transport

  @impl true
  def init(opts) do
    {path, opts} = Keyword.pop!(opts, :path)
    %{segments: String.split(path, "/", trim: true), transport: Transport.init(opts)}
  end

  @impl true
  def call(%Plug.Conn{method: "GET"} = conn, %{segments: segments}) do
    if mounted?(conn, segments) do
      conn
      |> put_resp_header("allow", "POST, DELETE")
      |> send_resp(405, "")
      |> halt()
    else
      conn
    end
  end

  def call(conn, %{segments: segments, transport: transport}) do
    if mounted?(conn, segments), do: Transport.call(conn, transport), else: conn
  end

  defp mounted?(conn, segments), do: Enum.take(conn.path_info, length(segments)) == segments
end
