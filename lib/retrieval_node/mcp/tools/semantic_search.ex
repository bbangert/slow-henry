defmodule RetrievalNode.MCP.Tools.SemanticSearch do
  @moduledoc """
  Hybrid semantic + keyword search across indexed code, GitHub pull requests,
  issues and releases, Jira issues, and Drive docs. Returns ranked back-links —
  `{source_type, repo, breadcrumb, metadata, score}` — **not** full content; expand a
  hit on a file with `get_file`, any other with `get_document`. A hit with `pr` (a pull
  request), `issue` (a GitHub issue) or `release` (its tag) in its metadata is not a
  file: its `url` is there, and the `state` of a pull request ("merged" or "open") or an
  issue ("open" or "closed").

  `author`, `reviewer` and `involves` take a GitHub login and narrow the results to what
  that person wrote or reviewed: `reviewer` finds pull requests, `author` issues and
  releases too, `involves` what either would. Files, Jira issues and Drive docs never
  match them. The hits have the `author` and the `reviewers` in their metadata. Bots and
  AI reviewers are not recorded as reviewers, nor is who only came after the first 50
  reviews of a pull request.

  Optional `rerank: true` reranks the top RRF candidates with a cross-encoder
  (experimental; adds latency and is off by default). When active, each result
  also carries `fused_score` — the original RRF score — alongside the rerank
  `score`, for comparing the two ranking modes. With no reranker running, the
  results are those of a search without `rerank`.

  Optional `graph: true` fuses a third ranking leg that matches the query's
  significant terms against code-graph entities (functions/classes/modules
  extracted from ASTs) and follows their mentions back to a chunk — surfaces
  a chunk reachable only through a symbol match, not just vector/keyword
  similarity (off by default).
  """
  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias RetrievalNode.Embedding.Unavailable
  alias RetrievalNode.MCP.Args
  alias RetrievalNode.Search

  # Friendly shorthands the caller may pass for `source`, mapped to the DB enum.
  @source_map %{"git" => "git_repo", "jira" => "jira_project", "drive" => "drive_folder"}

  schema do
    field(:query, :string, required: true, description: "Natural-language or keyword query")
    field(:source, :string, description: "Filter by source kind: git | jira | drive")
    field(:repo, :string, description: "Filter by repo slug (see list_repos)")
    field(:lang, :string, description: "Filter by language, e.g. python, elixir")

    field(:author, :string,
      description: "GitHub login: only the pull requests, issues and releases they wrote"
    )

    field(:reviewer, :string, description: "GitHub login: only the pull requests they reviewed")

    field(:involves, :string,
      description: "GitHub login: what they wrote, and the pull requests they reviewed"
    )

    field(:rerank, :boolean,
      description:
        "Experimental: rerank top candidates with a cross-encoder (adds latency; default off)"
    )

    field(:graph, :boolean,
      description:
        "Fuse code-graph symbol matches into ranking (entities extracted from ASTs; default off)"
    )
  end

  @impl true
  def execute(%{query: query} = params, frame) do
    with {:ok, source_type} <- normalize_source(Map.get(params, :source)),
         :ok <- logins(params) do
      opts =
        [
          source_type: source_type,
          repo: Map.get(params, :repo),
          lang: Map.get(params, :lang),
          author: Map.get(params, :author),
          reviewer: Map.get(params, :reviewer),
          involves: Map.get(params, :involves),
          rerank: Map.get(params, :rerank),
          graph: Map.get(params, :graph)
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      try do
        results = query |> Search.hybrid_search(opts) |> Enum.map(&result/1)
        {:reply, Response.json(Response.tool(), %{results: results}), frame}
      rescue
        e in Unavailable ->
          {:reply,
           Response.error(
             Response.tool(),
             "search is unavailable: the embedding server is not responding (#{Exception.message(e)})"
           ), frame}
      end
    else
      {:error, msg} ->
        {:reply, Response.error(Response.tool(), msg), frame}
    end
  end

  defp logins(params) do
    Enum.find_value([:author, :reviewer, :involves], :ok, fn name ->
      with :ok <- login(name, Map.get(params, name)), do: nil
    end)
  end

  defp login(_name, nil), do: :ok

  # Without the `@` that `HybridQuery` ignores too.
  defp login(name, value) do
    with :ok <- Args.text(name, value),
         do: Args.text(name, value |> String.trim() |> String.trim_leading("@"))
  end

  # Reject an unknown `source` rather than silently returning zero results.
  defp normalize_source(nil), do: {:ok, nil}

  defp normalize_source(source) when is_map_key(@source_map, source),
    do: {:ok, @source_map[source]}

  defp normalize_source(other),
    do: {:error, "unknown source #{inspect(other)} — use git | jira | drive"}

  defp result(hit) do
    %{
      chunk_id: hit.chunk.id,
      source_type: hit.chunk.source_type,
      repo: hit.chunk.repo,
      lang: hit.chunk.lang,
      breadcrumb: hit.chunk.context_breadcrumb,
      metadata: hit.chunk.metadata,
      score: hit.score
    }
    |> maybe_put_fused_score(hit)
  end

  defp maybe_put_fused_score(result, %{fused_score: fused_score}),
    do: Map.put(result, :fused_score, fused_score)

  defp maybe_put_fused_score(result, _hit), do: result
end
