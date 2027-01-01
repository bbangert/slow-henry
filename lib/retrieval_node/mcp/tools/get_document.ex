defmodule RetrievalNode.MCP.Tools.GetDocument do
  @moduledoc """
  Fetch the whole text of a document that is not a file of a repository: a GitHub pull
  request, issue or release, a Jira issue, or a Google Drive doc. It is the companion to
  the `semantic_search` hits that `get_file` can't expand.

  `id` is, from the hit's metadata, `path` (GitHub: `.git/pulls/12`, `.git/issues/7`),
  `issue_key` (Jira) or `doc_id` (Drive). A GitHub document also needs the hit's `repo`.

  Returns `{id, repo, source_type, metadata, content}`. `content` is markdown, put together
  from what is indexed: as of the last sync, with the secrets that were found redacted. Its
  blank lines may differ from the original: one may be added inside a long paragraph,
  list, table or code block, and repeated ones may be dropped.
  """
  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias RetrievalNode.Ingest
  alias RetrievalNode.MCP.Args

  schema do
    field(:id, :string,
      required: true,
      description:
        "From a semantic_search hit's metadata: path (GitHub, e.g. .git/pulls/12), " <>
          "issue_key (Jira) or doc_id (Drive)"
    )

    field(:repo, :string,
      description: "Repo slug (see list_repos); required for a GitHub document"
    )
  end

  @impl true
  def execute(%{id: id} = params, frame) do
    repo = Map.get(params, :repo)

    with :ok <- Args.text(:id, id),
         :ok <- Args.optional_text(:repo, repo),
         {:ok, document} <- Ingest.document(id, repo) do
      {:reply, Response.json(Response.tool(), document), frame}
    else
      {:error, reason} -> {:reply, Response.error(Response.tool(), format_error(reason)), frame}
    end
  end

  defp format_error(:repo_required), do: "repo is required for a GitHub document (the hit's repo)"
  defp format_error(:repo_not_found), do: "repo not found (see list_repos)"

  defp format_error(:document_not_found),
    do: "document not found — check id and repo (files of a repository: get_file)"

  defp format_error(:withheld), do: "document withheld: it could not be cleared of secrets"
  defp format_error(message) when is_binary(message), do: message
end
