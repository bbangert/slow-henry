defmodule RetrievalNode.Ingest.Drive do
  @moduledoc """
  Thin Google Drive client for incremental ingest via the **Changes API** cursor
  (`startPageToken`). Each sync fetches changes since the last cursor: changed Docs
  are exported as `text/markdown`; removed/unshared files are surfaced as deletions
  so their chunks can be pruned.

  Auth: an access token refreshed by `Google.OAuth` when its client and refresh
  token are all configured (retried once after a 401), else the static
  `config :retrieval_node, :drive, access_token:` (`DRIVE_ACCESS_TOKEN`), else
  `{:error, {:not_configured, vars}}` without any request. Req options are built
  from `req_options/0`, which tests override (via `Req.Test`) to avoid real HTTP.
  """

  alias RetrievalNode.Google.OAuth

  @type doc :: %{
          doc_id: String.t(),
          name: String.t(),
          text: String.t(),
          time: String.t() | nil
        }
  @type changes :: %{changed: [doc], removed: [String.t()], cursor: String.t() | nil}

  @doc """
  Fetch changes since `cursor` (an opaque `startPageToken`). With `cursor == nil`
  (first run) there is no valid token to page from — Drive tokens are opaque, so we
  can't fabricate one — so we seed it from `changes/getStartPageToken` and return an
  empty page carrying that cursor; the next run pages real changes from it. Returns
  `{:ok, %{changed:, removed:, cursor:}}`, `{:snooze, seconds}` when rate limited, or
  `{:error, reason}`.
  """
  @spec fetch_changes(String.t() | nil) ::
          {:ok, changes} | {:snooze, pos_integer()} | {:error, term()}
  def fetch_changes(nil) do
    case get(url: "/drive/v3/changes/startPageToken") do
      {:ok, %{status: 200, body: %{"startPageToken" => token}}} ->
        {:ok, %{changed: [], removed: [], cursor: token}}

      {:ok, resp} ->
        failure(resp)

      {:error, reason} ->
        {:error, reason}
    end
  end

  def fetch_changes(cursor) do
    params = [
      pageToken: cursor,
      fields: "newStartPageToken,changes(fileId,time,removed,file(id,name,mimeType))"
    ]

    case get(url: "/drive/v3/changes", params: params) do
      {:ok, %{status: 200, body: body}} -> {:ok, parse_changes(body)}
      {:ok, resp} -> failure(resp)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Split a Changes response into changed docs + removed ids + the next cursor."
  @spec parse_changes(map()) :: changes
  def parse_changes(body) do
    changes = body["changes"] || []

    {removed, present} =
      Enum.split_with(changes, fn c -> c["removed"] == true or is_nil(c["file"]) end)

    %{
      changed: present |> Enum.filter(&doc?/1) |> Enum.map(&to_doc/1),
      removed: Enum.map(removed, & &1["fileId"]),
      cursor: body["newStartPageToken"]
    }
  end

  # Drive renders an export on the fly: a long Doc takes well over Req's 15 s.
  # `receive_timeout` alone only bounds each wait for data, not the whole.
  @export_timeout :timer.minutes(2)

  # An image's alt text: escaped characters, balanced brackets, no blank line.
  @alt ~S/((?:\\.|\[[^\[\]\n]*\]|[^\[\]\\\n]|\n(?![ \t]*\n))*+)/

  @doc """
  Export a Google Doc as markdown text without its images, or
  `{:snooze, seconds}` when rate limited.
  """
  @spec export_doc(String.t()) :: {:ok, String.t()} | {:snooze, pos_integer()} | {:error, term()}
  def export_doc(file_id) do
    case get(
           # Encode the id as a single path segment — it comes from a Drive API
           # response, so don't let it inject extra path/query structure.
           url: "/drive/v3/files/#{URI.encode(file_id, &URI.char_unreserved?/1)}/export",
           params: [mimeType: "text/markdown"],
           receive_timeout: @export_timeout,
           request_timeout: @export_timeout
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, body |> to_string() |> strip_images()}
      {:ok, resp} -> failure(resp)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replaces the images Google inlines in a markdown export as base64 `data:` URIs
  (megabytes of them, for a few KB of text) by their alt text. They come as
  `![alt][image1]` with `[image1]: <data:...>` at the end, or `![alt](data:...)`.
  Images that point anywhere else are left alone.
  """
  @spec strip_images(String.t()) :: String.t()
  def strip_images(markdown) do
    definition = ~r/^\[([^\]\n]+)\]:[ \t]*<?data:image\/[^\s>]*+>?[^\n]*\n?/m
    inlined = MapSet.new(Regex.scan(definition, markdown), &Enum.at(&1, 1))
    text = String.replace(markdown, definition, "")
    text = String.replace(text, ~r/!\[#{@alt}\]\(<?data:image\/[^)\n]*+\)/, "\\1")

    Regex.replace(~r/!\[#{@alt}\]\[([^\]\n]+)\]/, text, fn image, alt, name ->
      if name in inlined, do: alt, else: image
    end)
  end

  defp doc?(change),
    do: get_in(change, ["file", "mimeType"]) == "application/vnd.google-apps.document"

  defp to_doc(change) do
    file = change["file"]
    %{doc_id: file["id"], name: file["name"], text: "", time: change["time"]}
  end

  # Drive reports a rate limit as a 429, or as a 403 naming it as the reason.
  defp failure(%{status: status, body: body} = resp) do
    if status == 429 or (status == 403 and rate_limit_reason?(body)),
      do: {:snooze, retry_after(resp)},
      else: {:error, {:drive_http, status, truncate(body)}}
  end

  defp rate_limit_reason?(%{"error" => %{"errors" => errors}}) when is_list(errors),
    do: Enum.any?(errors, &(&1["reason"] in ~w(rateLimitExceeded userRateLimitExceeded)))

  defp rate_limit_reason?(_body), do: false

  # Retry-After may be absent, an HTTP-date (RFC-allowed), or garbage — none of
  # which are a delta-seconds integer. Parse defensively and fall back to 60s so a
  # rate limit always yields {:snooze, _} rather than a raised (crashed) job.
  defp retry_after(resp) do
    with [value | _] <- Req.Response.get_header(resp, "retry-after"),
         {seconds, _} <- Integer.parse(value),
         true <- seconds > 0 do
      seconds
    else
      _ -> 60
    end
  end

  # Oban persists a failed job's error term to the jobs table (and logs it), so we
  # only keep a short, inspected prefix of the response body — enough to debug an
  # API error without spilling a full (potentially sensitive) payload into storage.
  defp truncate(body), do: body |> inspect(limit: 5, printable_limit: 200) |> String.slice(0, 200)

  defp get(options) do
    with {:ok, mode, token} <- auth() do
      case Req.get(req(token), options) do
        {:ok, %{status: 401}} when mode == :oauth -> retry_with_new_token(options)
        result -> result
      end
    end
  end

  defp retry_with_new_token(options) do
    OAuth.invalidate()

    with {:ok, token} <- OAuth.access_token() do
      Req.get(req(token), options)
    end
  end

  defp auth do
    case {OAuth.missing_vars(), config()[:access_token]} do
      {[], _} ->
        with {:ok, token} <- OAuth.access_token(), do: {:ok, :oauth, token}

      {vars, static} when static in [nil, ""] ->
        {:error, {:not_configured, vars}}

      {_, static} ->
        {:ok, :static, static}
    end
  end

  defp config, do: Application.get_env(:retrieval_node, :drive, [])

  defp req(token) do
    cfg = config()

    [
      base_url: cfg[:base_url] || "https://www.googleapis.com",
      auth: {:bearer, token},
      # We handle 429 ourselves ({:snooze, _}); disable Req's own retry.
      retry: false,
      # Real requests share the app-wide Finch pool started in the supervision
      # tree. Listed before the req_options() merge so a test override (a
      # Req.Test plug) wins — Req.Test doesn't use Finch at all.
      finch: RetrievalNode.Finch
    ]
    |> Keyword.merge(req_options())
    |> Req.new()
  end

  defp req_options, do: Application.get_env(:retrieval_node, :drive_req_options, [])
end
