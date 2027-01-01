defmodule RetrievalNode.GitHub.Client do
  @moduledoc """
  One GraphQL request to GitHub with `GitHub.token/0`, and what its answer means
  for a sync job.

  GitHub reports most failures, an exhausted rate limit included, with status 200
  and an `errors` list, so both are read here:

    * `{:snooze, seconds}`: a rate limit. Wait for `retry-after`, else for the
      reset of an exhausted primary limit, else a minute, as GitHub's docs ask.
    * `{:error, {:not_configured, vars}}`: no token, and no request was made.
    * `{:error, {:github_access, message}}`: the token was refused, or can't see
      the repository or the field asked for.
    * `{:error, :too_costly}`: GitHub gave up on the query (it stops one after 10
      seconds); a smaller page may pass.
    * `{:error, :invalid_cursor}`: the `after` cursor is no longer accepted.

  Oban stores a job's error, so no term holds the token or a whole response body.

  `:github_req_options` overrides Req's options (tests plug in `Req.Test`).
  """

  alias RetrievalNode.GitHub

  @url "https://api.github.com/graphql"
  # The primary limit resets every hour.
  @max_wait 3600
  @default_wait 60

  @type failure :: {:snooze, pos_integer()} | {:error, term()}

  @doc "Runs `query` and returns its `data`. An answer with any error is a failure."
  @spec graphql(String.t(), map()) :: {:ok, map()} | failure()
  def graphql(query, variables) do
    if GitHub.token(),
      do: request(%{query: query, variables: variables}),
      else: {:error, {:not_configured, ["GITHUB_TOKEN"]}}
  end

  defp request(payload) do
    case Req.post(req(), json: payload) do
      {:ok, %{status: 200, body: %{"errors" => [_ | _] = errors}} = resp} ->
        failed(resp, errors)

      {:ok, %{status: 200, body: %{"data" => %{} = data}}} ->
        {:ok, data}

      {:ok, resp} ->
        refused(resp)

      {:error, exception} ->
        {:error, {:github_request, reason(exception)}}
    end
  end

  # Only a connection error says why. Others may quote what was sent: an invalid
  # header's message holds the token.
  defp reason(%Req.TransportError{reason: reason}), do: reason
  defp reason(%struct{}), do: struct

  defp refused(%{status: 401}),
    do: {:error, {:github_access, "GitHub refused GITHUB_TOKEN (expired or revoked?)"}}

  defp refused(%{status: status}) when status in [502, 504], do: {:error, :too_costly}
  defp refused(%{status: 429} = resp), do: {:snooze, wait(resp)}

  defp refused(%{status: status, body: body} = resp) do
    cond do
      status != 403 -> {:error, {:github_http, status, excerpt(body)}}
      rate_limited?(resp, message(body)) -> {:snooze, wait(resp)}
      true -> {:error, {:github_access, excerpt(body)}}
    end
  end

  defp failed(resp, errors) do
    types = Enum.map(errors, & &1["type"])
    message = errors |> Enum.map_join("; ", &message/1) |> truncate()

    cond do
      "RATE_LIMITED" in types or rate_limited?(resp, message) ->
        {:snooze, wait(resp)}

      Enum.any?(types, &(&1 in ["NOT_FOUND", "FORBIDDEN", "INSUFFICIENT_SCOPES"])) ->
        {:error, {:github_access, message}}

      message =~ ~r/resource limits|timed? ?out|timeout/i ->
        {:error, :too_costly}

      message =~ ~r/valid cursor/i ->
        {:error, :invalid_cursor}

      true ->
        {:error, {:github, message}}
    end
  end

  defp rate_limited?(resp, message) do
    header(resp, "retry-after") != nil or header(resp, "x-ratelimit-remaining") == 0 or
      message =~ ~r/rate limit/i
  end

  defp wait(resp) do
    reset = header(resp, "x-ratelimit-reset")

    seconds =
      cond do
        seconds = header(resp, "retry-after") ->
          seconds

        header(resp, "x-ratelimit-remaining") == 0 and reset != nil ->
          reset - System.os_time(:second) + 1

        true ->
          @default_wait
      end

    seconds |> max(1) |> min(@max_wait)
  end

  defp header(resp, name) do
    with [value | _] <- Req.Response.get_header(resp, name),
         {number, ""} <- Integer.parse(value) do
      number
    else
      _ -> nil
    end
  end

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(_), do: ""

  defp excerpt(%{"message" => message}) when is_binary(message), do: truncate(message)
  defp excerpt(body), do: body |> inspect(limit: 5, printable_limit: 200) |> truncate()

  defp truncate(text), do: String.slice(text, 0, 300)

  defp req do
    [
      url: @url,
      # A function, so that the token is not in the options a crash would print.
      auth: fn -> {:bearer, GitHub.token() || ""} end,
      retry: false,
      redirect: false,
      finch: [name: RetrievalNode.Finch]
    ]
    |> Keyword.merge(Application.get_env(:retrieval_node, :github_req_options, []))
    |> Req.new()
  end
end
