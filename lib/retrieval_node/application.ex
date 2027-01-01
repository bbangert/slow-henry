defmodule RetrievalNode.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias RetrievalNode.SourcesFile.Watcher

  @impl true
  def start(_type, _args) do
    children =
      [
        RetrievalNodeWeb.Telemetry,
        RetrievalNode.Repo,
        {DNSCluster, query: Application.get_env(:retrieval_node, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: RetrievalNode.PubSub},
        # Shared HTTP connection pool for the Jira/Drive ingest clients (Req is
        # configured to use this pool by name rather than starting its own
        # default instance per request).
        {Finch, name: RetrievalNode.Finch},
        # The only writer of secrets.toml.
        RetrievalNode.Secrets,
        # Holds GitHub requests back during a rate limit.
        RetrievalNode.GitHub.Cooldown,
        # Owns the Drive source's cached Google access token.
        RetrievalNode.Google.OAuth,
        # The only one that refreshes, stores and forgets the GitHub App's tokens.
        RetrievalNode.GitHub.App,
        # Runs tree-sitter parses (see Chunking.TreeSitterImpl) isolated from
        # their callers via async_nolink + yield/shutdown.
        {Task.Supervisor, name: RetrievalNode.ChunkTaskSupervisor},
        # Runs Ingest.GitMirror's git subprocess tasks, likewise unlinked from
        # their callers (async_nolink + yield/shutdown).
        {Task.Supervisor, name: RetrievalNode.GitTaskSupervisor},
        # Runs MCP.Tools.Grep's per-repo workers. Separate from GitTaskSupervisor
        # on purpose: each worker is the caller that kills its git process when
        # the git task dies, so the two must not go down together.
        {Task.Supervisor, name: RetrievalNode.GrepTaskSupervisor},
        # Runs the query embed of Memory.Query.search/3 under a deadline.
        {Task.Supervisor, name: RetrievalNode.MemoryTaskSupervisor}
      ] ++
        embedding_children() ++
        reranking_children() ++
        [
          # Owns the per-source ingest boundary (Ingest.SourceOwner processes) —
          # must be up before Oban so a *Sync job's post-commit
          # Ingest.SourceOwner.notify/1 always finds Ingest.SourceSupervisor
          # registered, never races it.
          RetrievalNode.Ingest.Supervisor,
          {Oban, Application.fetch_env!(:retrieval_node, Oban)},
          # MCP server (streamable_http) — mounted on the Endpoint at /mcp. Anubis' own
          # `start` gate keys off the Phoenix serve-endpoints flag, which is off under
          # ConnTest, so we drive it from our own config (default on; a future
          # worker-only release can set `mcp_server_start: false`).
          {RetrievalNode.MCP.Server, transport: {:streamable_http, start: mcp_server_start?()}},
          # The vagus-memory server, mounted at /memory/mcp; same switch.
          {RetrievalNode.Memory.MCP.Server,
           transport: {:streamable_http, start: mcp_server_start?()}}
        ] ++
        sources_watcher() ++
        [
          # Start to serve requests, typically the last entry
          RetrievalNodeWeb.Endpoint
        ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: RetrievalNode.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    RetrievalNodeWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Applies sources.toml, which queues syncs: after Oban.
  defp sources_watcher do
    if path = Watcher.path(), do: [{Watcher, path: path}], else: []
  end

  # The embedding serving sub-tree loads a ~1.2 GB model and JIT-compiles it —
  # never in :test, where RetrievalNode.Embedding.StubImpl stands in.
  defp embedding_children do
    if embedding_serving_start?(), do: [RetrievalNode.Embedding.Supervisor], else: []
  end

  defp mcp_server_start?, do: Application.get_env(:retrieval_node, :mcp_server_start, true)

  # The reranking serving sub-tree loads the ~91 MB cross-encoder model and
  # JIT-compiles it — never in :test, where RetrievalNode.Reranking.StubImpl
  # stands in.
  defp reranking_children do
    if reranking_serving_start?(), do: [RetrievalNode.Reranking.Supervisor], else: []
  end

  defp reranking_serving_start?,
    do: Application.get_env(:retrieval_node, :reranking_serving_start, true)

  defp embedding_serving_start?,
    do: Application.get_env(:retrieval_node, :embedding_serving_start, true)
end
