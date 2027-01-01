defmodule RetrievalNode.Ingest.Jira do
  @moduledoc """
  Thin Jira Cloud REST client for incremental ingest of **resolved** issues
  (status category Done — open issues churn and aren't worth indexing), through
  the enhanced search (`/rest/api/3/search/jql`, paged by `nextPageToken`).
  Atlassian is removing the older search endpoint without `/jql`, CHANGE-2046.

  Each issue is rendered as markdown: a `# KEY: summary` heading, lines for
  type, status, resolution and the optional fields the project turns on
  (`assignee`, `reporter`, `parent`: the epic, for a story), then its
  description (`Jira.Adf`). The same fields are kept as chunk metadata, except
  the summaries: only the text is scrubbed for secrets, so metadata holds no
  free text from an issue.

  Credentials come from `RetrievalNode.Jira.Credentials`. The Req request is built
  from `req_options/0`, which tests override (via `Req.Test`) to avoid real HTTP.
  """

  alias RetrievalNode.Ingest.Jira.Adf
  alias RetrievalNode.Jira.Credentials

  @fields ~w(summary description resolutiondate issuetype status resolution)
  # Jira may return fewer per page when many fields are requested.
  @page_size 100

  # Each is both a `[[jira]]` option in sources.toml and a Jira field id.
  @optional_fields ~w(assignee reporter parent)

  @type issue :: %{
          key: String.t(),
          text: String.t(),
          resolutiondate: String.t() | nil,
          metadata: map()
        }

  @doc "The fields a Jira project can additionally index, off by default."
  @spec optional_fields() :: [String.t()]
  def optional_fields, do: @optional_fields

  @doc "The optional fields a source's `config` turns on, in `optional_fields/0` order."
  @spec enabled_fields(map() | nil) :: [String.t()]
  def enabled_fields(config),
    do: Enum.filter(@optional_fields, &(Map.get(config || %{}, &1) == true))

  @doc """
  One page of the issues in `project_key` resolved since `watermark` (a Jira
  timestamp, or nil for a full backfill), oldest resolution first. `page_token`
  is nil for the first page; a later page must be asked for with the same
  watermark that produced its token. `optional` is the optional fields to fetch.

  The credentials are the caller's, who asks for every page with the same ones: what
  is connected can change in between, and a page token means nothing to another site.

  Returns `{:ok, issues, next_page_token}` (nil on the last page),
  `{:snooze, seconds}` on a 429 (rate limit), or `{:error, reason}`.
  """
  @spec fetch_resolved_page(
          Credentials.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          [String.t()]
        ) ::
          {:ok, [issue], String.t() | nil} | {:snooze, pos_integer()} | {:error, term()}
  def fetch_resolved_page(credentials, project_key, watermark, page_token, optional \\ []),
    do: search(credentials, build_jql(project_key, watermark), page_token, optional)

  @doc """
  Every issue with one of these keys, whatever its status, with the `optional`
  fields. A key Jira has no issue for is left out.
  """
  @spec fetch_keys([String.t()], [String.t()]) ::
          {:ok, [issue]} | {:snooze, pos_integer()} | {:error, term()}
  def fetch_keys(keys, optional \\ []) do
    with {:ok, credentials} <- Credentials.get(), do: fetch_keys(credentials, keys, optional)
  end

  # Jira may refuse a whole query (400) for one key that doesn't exist. Halve it
  # until the refused key is alone, and leave that one out.
  defp fetch_keys(credentials, keys, optional) do
    jql = "key in (#{Enum.map_join(keys, ", ", &~s|"#{&1}"|)}) ORDER BY key ASC"

    case {all_pages(credentials, jql, optional, nil, [], length(keys)), keys} do
      {{:error, {:jira_http, 400, _}}, [_]} ->
        {:ok, []}

      {{:error, {:jira_http, 400, _}}, _} ->
        {left, right} = Enum.split(keys, div(length(keys), 2))

        with {:ok, a} <- fetch_keys(credentials, left, optional),
             {:ok, b} <- fetch_keys(credentials, right, optional),
             do: {:ok, a ++ b}

      {result, _} ->
        result
    end
  end

  # At most `left` pages: a page holds at least one of the keys.
  defp all_pages(_credentials, _jql, _optional, _token, _acc, 0), do: {:error, :too_many_pages}

  defp all_pages(credentials, jql, optional, token, acc, left) do
    case search(credentials, jql, token, optional) do
      {:ok, issues, nil} -> {:ok, acc ++ issues}
      {:ok, issues, next} -> all_pages(credentials, jql, optional, next, acc ++ issues, left - 1)
      stop -> stop
    end
  end

  @doc """
  Checks credentials someone typed by asking Jira who they belong to. Returns the
  account's display name and the credentials to store. `site` can only be a site
  under atlassian.net (`Credentials.normalize_site/1`), else `:invalid_site`.

  A token with scopes is refused by the site itself and only accepted by
  Atlassian's gateway, `https://api.atlassian.com/ex/jira/<cloudId>`, so a refusal
  is tried again there. The token needs the classic scopes `read:jira-user` (this
  check) and `read:jira-work` (the sync).

  `{:error, {:unauthorized, status, message}}` carries the gateway's message when
  it refused too: it is the one that says which scope is missing.
  """
  @spec connect(String.t(), String.t(), String.t()) ::
          {:ok, String.t(), Credentials.t()} | {:error, term()}
  def connect(site, email, api_token) do
    with {:ok, base_url} <- Credentials.normalize_site(site),
         credentials = %Credentials{base_url: base_url, email: email, api_token: api_token},
         {:error, {:unauthorized, _, _}} = refused <- myself(credentials) do
      connect_gateway(credentials, refused)
    else
      :error -> {:error, :invalid_site}
      result -> result
    end
  end

  defp connect_gateway(%Credentials{base_url: site} = credentials, refused) do
    gateway = "https://api.atlassian.com/ex/jira/"

    with {:ok, id} <- cloud_id(site),
         {:ok, _, _} = connected <-
           myself(%{credentials | base_url: gateway <> id, site_url: site}) do
      connected
    else
      {:error, reason} -> if conclusive?(reason), do: {:error, reason}, else: refused
    end
  end

  # Whether the gateway says more than the site's refusal. An outage does: the site
  # refuses every token with scopes, so the token may well be good.
  defp conclusive?({:unauthorized, _, _}), do: true
  defp conclusive?({:jira_http, status}), do: status == 429 or status >= 500
  defp conclusive?(%{__exception__: true}), do: true
  defp conclusive?(_reason), do: false

  # Without following a redirect: a site that answers with one isn't serving Jira.
  defp myself(credentials) do
    case Req.get(req(credentials), url: "/rest/api/3/myself", redirect: false) do
      {:ok, %{status: 200, body: %{"displayName" => name}}} when is_binary(name) ->
        {:ok, name, credentials}

      {:ok, %{status: status, body: body}} when status in [401, 403] ->
        {:error, {:unauthorized, status, refusal(body)}}

      {:ok, %{status: 200}} ->
        {:error, :invalid_response}

      {:ok, %{status: status}} ->
        {:error, {:jira_http, status}}

      {:error, reason} ->
        {:error, request_error(reason)}
    end
  end

  # Other exceptions may hold the response (a body that isn't JSON).
  defp request_error(%module{} = error) when module in [Req.TransportError, Req.HTTPError],
    do: error

  defp request_error(_exception), do: :invalid_response

  # Public, so it is asked without the credentials.
  defp cloud_id(site) do
    case Req.get(req(site), url: "/_edge/tenant_info", redirect: false) do
      {:ok, %{status: 200, body: %{"cloudId" => id}}} when is_binary(id) ->
        if id =~ ~r/\A[A-Za-z0-9-]+\z/, do: {:ok, id}, else: {:error, :invalid_response}

      {:ok, %{status: status}} ->
        {:error, {:jira_http, status}}

      {:error, reason} ->
        {:error, request_error(reason)}
    end
  end

  # Jira explains itself in `errorMessages`, the gateway in `message`.
  defp refusal(%{"errorMessages" => [message | _]}) when is_binary(message), do: short(message)
  defp refusal(%{"message" => message}) when is_binary(message), do: short(message)
  defp refusal(_body), do: nil

  defp short(message), do: String.slice(message, 0, 200)

  defp search(credentials, jql, page_token, optional) do
    params =
      [jql: jql, fields: Enum.join(@fields ++ optional, ","), maxResults: @page_size] ++
        if(page_token, do: [nextPageToken: page_token], else: [])

    case Req.get(req(credentials), url: "/rest/api/3/search/jql", params: params) do
      {:ok, %{status: 200, body: %{"issues" => issues} = body}} when is_list(issues) ->
        next = next_page_token(body)

        # Following it would read this page for ever.
        if next && next == page_token,
          do: {:error, :repeated_page_token},
          else: {:ok, parse_issues(body, Credentials.site_url(credentials), optional), next}

      {:ok, %{status: 429} = resp} ->
        {:snooze, retry_after(resp)}

      # Also a 200 that isn't a search result (a wrong base URL, a proxy page).
      {:ok, %{status: status, body: body}} ->
        {:error, {:jira_http, status, truncate(body)}}

      {:error, reason} ->
        {:error, request_error(reason)}
    end
  end

  # The last page omits the token; don't rely on `isLast` alone.
  defp next_page_token(%{"isLast" => true}), do: nil

  defp next_page_token(%{"nextPageToken" => token}) when is_binary(token) and token != "",
    do: token

  defp next_page_token(_body), do: nil

  @doc """
  Build the incremental JQL. Public for testing the watermark clause.

  JQL accepts no ISO-8601 timestamp and reads a date in the account's time zone,
  so the clause starts a day before the watermark's date. The overlap also
  catches issues the search index had not caught up with; the owner skips what
  didn't change.
  """
  @spec build_jql(String.t(), String.t() | nil) :: String.t()
  def build_jql(project_key, watermark) do
    since =
      if watermark, do: ~s| AND resolutiondate >= "#{day_before(watermark)}"|, else: ""

    ~s|project = "#{project_key}" AND statusCategory = Done#{since} | <>
      "ORDER BY resolutiondate ASC, key ASC"
  end

  defp day_before(watermark) do
    watermark |> String.slice(0, 10) |> Date.from_iso8601!() |> Date.add(-1) |> Date.to_iso8601()
  end

  @doc """
  Map a Jira search response body into issues, keeping of the optional fields
  only those in `optional`. `site_url` builds each issue's browse link. Public
  for testing parsing.
  """
  @spec parse_issues(map(), String.t() | nil, [String.t()]) :: [issue]
  def parse_issues(body, site_url \\ nil, optional \\ [])

  def parse_issues(%{"issues" => issues}, site_url, optional) do
    Enum.map(issues, fn issue ->
      fields = issue["fields"] || %{}
      key = issue["key"]
      metadata = metadata(key, fields, site_url, optional)

      %{
        key: key,
        text: issue_text(key, fields, metadata),
        resolutiondate: fields["resolutiondate"],
        metadata: metadata
      }
    end)
  end

  def parse_issues(_body, _site_url, _optional), do: []

  # Only what is set: an unassigned issue has no "assignee" key.
  defp metadata(key, fields, site_url, optional) do
    %{
      "issue_key" => key,
      "url" => site_url && "#{String.trim_trailing(site_url, "/")}/browse/#{key}",
      "resolutiondate" => fields["resolutiondate"],
      "issue_type" => get_in(fields, ["issuetype", "name"]),
      "status" => get_in(fields, ["status", "name"]),
      "resolution" => get_in(fields, ["resolution", "name"])
    }
    |> Map.merge(optional |> Enum.map(&optional_metadata(&1, fields)) |> merge_all())
    |> Map.reject(fn {_k, v} -> blank?(v) end)
  end

  defp merge_all(maps), do: Enum.reduce(maps, %{}, &Map.merge/2)

  defp optional_metadata("parent", fields) do
    %{
      "parent" => get_in(fields, ["parent", "key"]),
      "parent_type" => get_in(fields, ["parent", "fields", "issuetype", "name"])
    }
  end

  defp optional_metadata(person, fields),
    do: %{person => get_in(fields, [person, "displayName"])}

  defp issue_text(key, fields, m) do
    resolved =
      if is_binary(m["resolutiondate"]), do: String.slice(m["resolutiondate"], 0, 10)

    parent_type = if m["parent_type"], do: " (#{m["parent_type"]})"
    parent_summary = get_in(fields, ["parent", "fields", "summary"])
    parent = if m["parent"], do: join(["#{m["parent"]}#{parent_type}", parent_summary], ": ")

    header =
      join(
        [
          join(["# #{key}", fields["summary"]], ": "),
          labelled([
            {"Type", m["issue_type"]},
            {"Status", join([m["status"], m["resolution"]], ", ")},
            {"Resolved", resolved}
          ]),
          labelled([{"Assignee", m["assignee"]}, {"Reporter", m["reporter"]}]),
          labelled([{"Parent", parent}])
        ],
        "\n"
      )

    # The description's own headings go under the issue's `#` heading.
    join([header, Adf.to_markdown(fields["description"], heading_offset: 1)], "\n\n")
  end

  defp labelled(pairs) do
    pairs
    |> Enum.reject(fn {_label, v} -> blank?(v) end)
    |> Enum.map_join(" · ", fn {label, v} -> "#{label}: #{v}" end)
  end

  defp join(parts, separator), do: parts |> Enum.reject(&blank?/1) |> Enum.join(separator)

  defp blank?(v), do: v in [nil, ""]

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

  defp req(%Credentials{} = credentials) do
    credentials.base_url
    |> req()
    |> Req.merge(auth: {:basic, "#{credentials.email}:#{credentials.api_token}"})
  end

  defp req(base_url) do
    [
      base_url: base_url,
      # We handle 429 ourselves ({:snooze, _}); disable Req's own retry so it
      # doesn't block for ~a minute backing off before returning.
      retry: false,
      # Real requests share the app-wide Finch pool started in the supervision
      # tree. Listed before the req_options() merge so a test override (a
      # Req.Test plug) wins — Req.Test doesn't use Finch at all.
      finch: [name: RetrievalNode.Finch]
    ]
    |> Keyword.merge(req_options())
    |> Req.new()
  end

  # Overridden in tests to inject a Req.Test plug (no real HTTP).
  defp req_options, do: Application.get_env(:retrieval_node, :jira_req_options, [])
end
