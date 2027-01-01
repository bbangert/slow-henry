defmodule RetrievalNode.GitHub.Client do
  @moduledoc """
  One GraphQL request to GitHub with `GitHub.credential/0`, and what its answer means
  for a sync job. While one is rate limited, none is sent for any source (`Cooldown`).

  GitHub reports most failures, an exhausted rate limit included, with status 200
  and an `errors` list, so both are read here:

    * `{:snooze, seconds}`: a rate limit, and GitHub said how long to wait: by
      `retry-after`, by the reset of an exhausted primary limit, or the later of both.
    * `{:error, :rate_limited}`: a secondary rate limit without a time. GitHub's docs
      ask for at least a minute, longer each time, and to give up in the end.
    * `{:error, {:not_configured, vars}}`: no token, and no request was made.
    * `{:error, {:github_access, message}}`: the token was refused, can't see the
      repository or the field asked for, or couldn't be refreshed (no request then).
    * `{:error, :too_costly}`: GitHub gave up on the query (it stops one after 10
      seconds) or didn't answer, or the answer is too big; a smaller page may pass.
    * `{:error, :invalid_cursor}`: the `after` cursor is no longer accepted.

  Oban stores a job's error, so no term holds the token or a whole response body.
  """

  alias RetrievalNode.GitHub
  alias RetrievalNode.GitHub.Cooldown

  @url "https://api.github.com/graphql"
  # No limit of GitHub's lasts longer: a bigger value would be a mistake, and the
  # source would not sync again until then.
  @max_wait 24 * 3600
  @max_bytes 32 * 1024 * 1024

  @type failure :: {:snooze, pos_integer()} | {:error, term()}

  @doc "Runs `query` and returns its `data`. An answer with any error is a failure."
  @spec graphql(String.t(), map()) :: {:ok, map()} | failure()
  def graphql(query, variables) do
    case {GitHub.credential(), Cooldown.left()} do
      {nil, _} -> {:error, {:not_configured, ["GITHUB_TOKEN"]}}
      {{:error, message}, _} -> {:error, {:github_access, message}}
      {_, seconds} when seconds > 0 -> {:snooze, seconds}
      {credential, 0} -> request(%{query: query, variables: variables}, credential)
    end
  end

  defp request(payload, {source, token}) do
    # A function, so that the token is not in the options a crash would print.
    case req(fn -> {:bearer, token} end)
         |> Req.post(json: payload, into: &collect/2)
         |> decode() do
      {:ok, %{status: 200, body: %{"errors" => [_ | _] = errors}} = resp} ->
        failed(resp, errors)

      {:ok, %{status: 200, body: %{"data" => %{} = data}} = resp} ->
        Cooldown.succeeded()
        if header(resp, "x-ratelimit-remaining") == 0, do: wait(resp)
        {:ok, data}

      {:ok, %{status: 401}} ->
        {:error, {:github_access, unauthorized(source)}}

      {:ok, resp} ->
        refused(resp)

      {:error, reason} when reason == :too_costly or reason.reason == :timeout ->
        {:error, :too_costly}

      {:error, exception} ->
        {:error, {:github_request, reason(exception)}}
    end
  end

  # Counts what was read, which is not compressed (Req asks for that only when it
  # collects the body itself), and stops at the limit.
  defp collect({:data, data}, {req, resp}) do
    size = Req.Response.get_private(resp, :bytes, 0) + byte_size(data)
    resp = Req.Response.put_private(resp, :bytes, size)

    if size > @max_bytes,
      do: {:halt, {req, resp}},
      else: {:cont, {req, %{resp | body: [resp.body, data]}}}
  end

  defp decode({:ok, resp}) do
    if Req.Response.get_private(resp, :bytes, 0) > @max_bytes do
      {:error, :too_costly}
    else
      body = IO.iodata_to_binary(resp.body)

      # Copied strings, or any one kept would keep the whole body.
      case Jason.decode(body, strings: :copy) do
        {:ok, json} -> {:ok, %{resp | body: json}}
        {:error, _not_json} -> {:ok, %{resp | body: body}}
      end
    end
  end

  defp decode(error), do: error

  # Only a connection error says why. Others may quote what was sent: an invalid
  # header's message holds the token.
  defp reason(%Req.TransportError{reason: reason}), do: reason
  defp reason(%struct{}), do: struct

  defp unauthorized(:env), do: "GitHub refused GITHUB_TOKEN (expired or revoked?)"

  defp unauthorized(:app),
    do: "GitHub refused the GitHub App (revoked?): connect it again on the settings page"

  defp refused(%{status: status}) when status in [502, 504], do: {:error, :too_costly}
  defp refused(%{status: 429} = resp), do: wait(resp)

  defp refused(%{status: status, body: body} = resp) do
    cond do
      status != 403 -> {:error, {:github_http, status, excerpt(body)}}
      rate_limited?(resp, message(body)) -> wait(resp)
      true -> {:error, {:github_access, excerpt(body)}}
    end
  end

  defp failed(resp, errors) do
    types = Enum.map(errors, & &1["type"])
    message = errors |> Enum.map_join("; ", &message/1) |> truncate()

    cond do
      "RATE_LIMITED" in types or rate_limited?(resp, message) ->
        wait(resp)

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

  # At least a minute for a reset, which this clock may take to be past already.
  defp wait(resp) do
    reset =
      if header(resp, "x-ratelimit-remaining") == 0 && header(resp, "x-ratelimit-reset"),
        do: max(header(resp, "x-ratelimit-reset") - System.os_time(:second) + 1, 60)

    case Enum.reject([header(resp, "retry-after"), reset], &is_nil/1) do
      [] ->
        Cooldown.start(nil)
        {:error, :rate_limited}

      waits ->
        seconds = waits |> Enum.max() |> max(1) |> min(@max_wait)
        Cooldown.start(seconds)
        {:snooze, seconds}
    end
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

  defp req(auth) do
    [
      url: @url,
      auth: auth,
      retry: false,
      redirect: false,
      finch: [name: RetrievalNode.Finch]
    ]
    |> Keyword.merge(Application.get_env(:retrieval_node, :github_req_options, []))
    |> Req.new()
  end
end
