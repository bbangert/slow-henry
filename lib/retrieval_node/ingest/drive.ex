defmodule RetrievalNode.Ingest.Drive do
  @moduledoc """
  Thin Google Drive client for `Ingest.Workers.DriveSync`. Each call fetches one
  page or one object, from My Drive and shared drives alike, so the caller
  decides how far to go; which files count is `Ingest.DrivePolicy`'s.

  Results are `{:ok, _}`, `{:snooze, seconds}` when rate limited, or
  `{:error, reason}`.

  Auth: an access token refreshed by `Google.OAuth` when its client and refresh
  token are all configured (retried once after a 401), else the static
  `config :retrieval_node, :drive, access_token:` (`DRIVE_ACCESS_TOKEN`), else
  `{:error, {:not_configured, vars}}` without any request. Req options are built
  from `req_options/0`, which tests override (via `Req.Test`) to avoid real HTTP.
  """

  alias RetrievalNode.Google.OAuth

  @doc_mime "application/vnd.google-apps.document"
  @folder_mime "application/vnd.google-apps.folder"
  @file_fields "id,name,mimeType,parents,driveId,trashed,modifiedTime,webViewLink," <>
                 "ownedByMe,sharedWithMeTime"
  @page_size 100

  @type file :: %{
          doc_id: String.t(),
          name: String.t() | nil,
          mime_type: String.t() | nil,
          modified_time: String.t() | nil,
          url: String.t() | nil,
          parents: [String.t()],
          drive_id: String.t() | nil,
          trashed: boolean(),
          owned_by_me: boolean(),
          shared_with_me: boolean()
        }
  @typedoc "Something to list, JSON-shaped because a job carries it in its args."
  @type listing :: %{String.t() => String.t() | nil}
  @type failure :: {:snooze, pos_integer()} | {:error, term()}

  @doc "The token marking \"now\" in the changes feed."
  @spec start_page_token() :: {:ok, String.t()} | failure()
  def start_page_token do
    with {:ok, body} <- get_body("/changes/startPageToken", supportsAllDrives: true) do
      {:ok, body["startPageToken"]}
    end
  end

  @doc """
  One page of the changes since `token`: what each touched file is now (`nil`
  once it is gone for this account), the token to read on from, and whether that
  was the last page. A page token stays valid, so each one can be kept as the
  cursor.
  """
  @spec changes(String.t()) ::
          {:ok, %{files: [{String.t(), file() | nil}], next: String.t(), last?: boolean()}}
          | failure()
  def changes(token) do
    params = [
      pageToken: token,
      pageSize: @page_size,
      supportsAllDrives: true,
      includeItemsFromAllDrives: true,
      # Show a file that left the feed, but that the account can still read.
      includeCorpusRemovals: true,
      fields:
        "nextPageToken,newStartPageToken,changes(fileId,changeType,removed,file(#{@file_fields}))"
    ]

    with {:ok, body} <- get_body("/changes", params) do
      files = touched(body["changes"] || [])

      case body do
        %{"nextPageToken" => next} -> {:ok, %{files: files, next: next, last?: false}}
        %{"newStartPageToken" => next} -> {:ok, %{files: files, next: next, last?: true}}
        _ -> {:error, :changes_without_cursor}
      end
    end
  end

  # A change to a shared drive itself has no fileId. Of several changes to one
  # file, the last one counts.
  defp touched(changes) do
    for(%{"fileId" => id} = change <- changes, do: {id, current_file(change)})
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  # Even a `removed` file comes along while the account can still read it.
  defp current_file(change), do: change["file"] && to_file(change["file"])

  @doc """
  One page of a listing: its Docs, its direct sub-folders (as listings) and the
  next page's token. Something that no longer exists lists nothing.
  """
  @spec list(listing(), String.t() | nil) ::
          {:ok, %{files: [file()], folders: [listing()], next: String.t() | nil}} | failure()
  def list(listing, page_token) do
    params =
      [
        q: query(listing),
        pageSize: @page_size,
        supportsAllDrives: true,
        includeItemsFromAllDrives: true,
        fields: "nextPageToken,files(#{@file_fields})"
      ] ++ corpus(listing) ++ if(page_token, do: [pageToken: page_token], else: [])

    case get_body("/files", params) do
      {:ok, body} ->
        {folders, files} =
          (body["files"] || [])
          |> Enum.map(&to_file/1)
          |> Enum.split_with(&(&1.mime_type == @folder_mime))

        {:ok, %{files: files, folders: Enum.map(folders, &folder/1), next: body["nextPageToken"]}}

      {:error, {:drive_http, 404, _}} ->
        {:ok, %{files: [], folders: [], next: nil}}

      other ->
        other
    end
  end

  defp query(%{"kind" => "my_drive"}), do: "'me' in owners and #{docs()}"
  defp query(%{"kind" => "shared_with_me"}), do: "sharedWithMe = true and #{docs()}"
  defp query(%{"kind" => "drive"}), do: docs()

  defp query(%{"kind" => "folder", "id" => id}) do
    "'#{escape(id)}' in parents and trashed = false and " <>
      "(mimeType = '#{@doc_mime}' or mimeType = '#{@folder_mime}')"
  end

  defp docs, do: "mimeType = '#{@doc_mime}' and trashed = false"

  # Google advises against `allDrives`, which can also answer incompletely.
  defp corpus(%{"drive_id" => id}) when is_binary(id), do: [corpora: "drive", driveId: id]
  defp corpus(_listing), do: [corpora: "user"]

  defp folder(file), do: %{"kind" => "folder", "id" => file.doc_id, "drive_id" => file.drive_id}

  @doc "The listing for an `include` id: a shared drive's or a folder's."
  @spec include_listing(String.t()) :: {:ok, listing()} | {:error, :not_a_folder} | failure()
  def include_listing(id) do
    case get_body("/drives/#{segment(id)}", fields: "id") do
      {:ok, _drive} ->
        {:ok, %{"kind" => "drive", "drive_id" => id}}

      {:error, {:drive_http, 404, _}} ->
        with {:ok, file} <- get_file(id), do: folder_listing(file)

      other ->
        other
    end
  end

  defp folder_listing(%{mime_type: @folder_mime} = file), do: {:ok, folder(file)}
  defp folder_listing(_file), do: {:error, :not_a_folder}

  @spec get_file(String.t()) :: {:ok, file()} | failure()
  def get_file(id) do
    params = [supportsAllDrives: true, fields: @file_fields]
    with {:ok, body} <- get_body("/files/#{segment(id)}", params), do: {:ok, to_file(body)}
  end

  # Drive renders an export on the fly: a long Doc takes well over Req's 15 s.
  @export_timeout :timer.minutes(2)

  # An image's alt text: escaped characters, balanced brackets, no blank line.
  @alt ~S/((?:\\.|\[[^\[\]\n]*\]|[^\[\]\\\n]|\n(?![ \t]*\n))*+)/

  @doc "A Google Doc as markdown, without its images."
  @spec export_doc(String.t()) :: {:ok, String.t()} | failure()
  def export_doc(id) do
    with {:ok, body} <-
           get_body("/files/#{segment(id)}/export", [mimeType: "text/markdown"],
             receive_timeout: @export_timeout,
             request_timeout: @export_timeout
           ) do
      {:ok, body |> to_string() |> strip_images()}
    end
  end

  @doc """
  Whether a request failed for good because of the object it asked for (gone,
  forbidden, too large to export). Asking again won't help, and other objects
  may still work.
  """
  @spec refused?(term()) :: boolean()
  def refused?({:drive_http, status, _body}), do: status in 400..499 and status not in [401, 408]
  def refused?(_reason), do: false

  @doc """
  Whether a request failed because of the credentials, or of what they or the
  Cloud project may do: every other request would fail too.
  """
  @spec unauthorized?(term()) :: boolean()
  def unauthorized?({:not_configured, _vars}), do: true
  def unauthorized?({:google_oauth, _status, _code}), do: true
  def unauthorized?({:drive_http, 401, _body}), do: true
  def unauthorized?({:drive_forbidden, _reason}), do: true
  def unauthorized?(_reason), do: false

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

  defp to_file(file) do
    %{
      doc_id: file["id"],
      name: file["name"],
      mime_type: file["mimeType"],
      modified_time: file["modifiedTime"],
      url: file["webViewLink"],
      parents: file["parents"] || [],
      drive_id: file["driveId"],
      trashed: file["trashed"] == true,
      owned_by_me: file["ownedByMe"] == true,
      shared_with_me: is_binary(file["sharedWithMeTime"])
    }
  end

  @doc "Whether a file is a Google Doc that isn't in the trash."
  @spec live_doc?(file()) :: boolean()
  def live_doc?(file), do: file.mime_type == @doc_mime and not file.trashed

  # Ids come from API responses and sources.toml: keep each one a single path
  # segment, or a single string literal in a query.
  defp segment(id), do: URI.encode(id, &URI.char_unreserved?/1)
  defp escape(id), do: id |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")

  defp get_body(path, params, options \\ []) do
    case get([url: "/drive/v3" <> path, params: params] ++ options) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, resp} -> failure(resp)
      {:error, reason} -> {:error, reason}
    end
  end

  # Drive reports a rate limit as a 429, or as a 403 naming it as the reason. A
  # 403 can also be about the account or the project instead of the object.
  @limit_reasons ~w(rateLimitExceeded userRateLimitExceeded dailyLimitExceeded)
  @account_reasons ~w(insufficientPermissions accessNotConfigured domainPolicy)

  defp failure(%{status: status, body: body} = resp) do
    reasons = if status == 403, do: forbidden_reasons(body), else: []
    account = Enum.find(reasons, &(&1 in @account_reasons))

    cond do
      status == 429 or Enum.any?(reasons, &(&1 in @limit_reasons)) -> {:snooze, retry_after(resp)}
      account -> {:error, {:drive_forbidden, account}}
      true -> {:error, {:drive_http, status, truncate(body)}}
    end
  end

  defp forbidden_reasons(%{"error" => %{"errors" => errors}}) when is_list(errors),
    do: for(%{"reason" => reason} <- errors, do: reason)

  defp forbidden_reasons(_body), do: []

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
      # The whole answer, where `receive_timeout` bounds each wait for data.
      request_timeout: :timer.minutes(1),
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
