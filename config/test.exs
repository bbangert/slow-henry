import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :retrieval_node, RetrievalNode.Repo,
  username: "postgres",
  password: "postgres",
  # Always localhost (the devcontainer's Postgres 18 + pgvector), never PGHOST
  # from .env: tests must not touch a real database. PGPORT still overrides.
  hostname: "localhost",
  port: String.to_integer(System.get_env("PGPORT") || "5432"),
  database: "retrieval_node_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :retrieval_node, RetrievalNodeWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "xb1wf/fcqJ0Rk9mNgKpfMZUAAtw6bU69r+T/hwbLQMWYaM5H4XVE/KscBWTwAstZ",
  server: false

# Shrink the RRF candidate pool so filter-isolation tests can force pool
# starvation (proving filters apply inside both CTEs) without seeding 200+ rows.
config :retrieval_node, :rrf_candidate_pool, 5

# Keep the test suite NIF-free: use the pure-Elixir heuristic chunker rather
# than the tree-sitter NIF, so tests never load a native grammar or risk a
# C-level crash taking the runner down.
config :retrieval_node, chunking_impl: RetrievalNode.Chunking.HeuristicImpl

# Short chunk timeout so the guarded-timeout test resolves fast (not the 5s prod default).
config :retrieval_node, :chunking, call_timeout_ms: 100

# Oban in :manual testing mode — jobs are not run automatically; tests drive them
# via Oban.Testing (perform_job / assert_enqueued).
config :retrieval_node, Oban, testing: :manual

# Discovery-worker tests (RepoSync/DriveSync/JiraSync) must not spawn real
# Ingest.SourceOwner processes that then race the DataCase sandbox — a
# *Sync job's post-commit SourceOwner.notify/1 is a no-op under this flag.
# Owner tests (source_owner_test.exs) start owners explicitly (start_supervised
# / DynamicSupervisor.start_child) and drive SourceOwner.drain/1 synchronously,
# which bypasses this gate entirely; the "notify/1 coalescing" describe block
# opts back in locally where it needs notify/1 itself under test.
config :retrieval_node, :source_owner_notify, false

# Ingest.Supervisor's boot-time resume Task is otherwise also gated on Oban's
# testing: :manual (see Ingest.Supervisor.ingest_vm?/0), which already covers
# the test env above — setting this explicitly is belt-and-suspenders and
# documents the intent independently of that second gate.
config :retrieval_node, :ingest_resume_on_boot, false

# Placeholder credentials so the Jira/Drive clients issue requests (all of which
# tests answer with Req.Test). Google OAuth is left unconfigured.
config :retrieval_node, :jira,
  base_url: "https://jira.test",
  email: "test@example.com",
  api_token: "test-token"

config :retrieval_node, :drive, access_token: "test-token"

# A test that forgets its stub raises instead of reaching the real service.
for key <-
      ~w(jira_req_options drive_req_options google_req_options github_req_options github_oauth_req_options)a do
  config :retrieval_node, key, plug: {Req.Test, RetrievalNode.NoStub}
end

# Never the dev data directory. Tests that store something use their own.
config :retrieval_node,
       :data_dir,
       Path.join(System.tmp_dir!(), "retrieval_node_test#{System.get_env("MIX_TEST_PARTITION")}")

# Model-free embedding so the ingest pipeline (Ingest.FileIngest) is testable
# without downloading nomic-embed-text or compiling EXLA.
config :retrieval_node, embedding_impl: RetrievalNode.Embedding.StubImpl

# Never start the real Nx.Serving sub-tree in test — it would load the ~1.2 GB
# model and JIT-compile it. StubImpl (above) stands in for RetrievalNode.Embedding.
config :retrieval_node, embedding_serving_start: false

# Model-free reranking so query-time reranking code is testable without
# downloading the cross-encoder model or compiling EXLA.
config :retrieval_node, reranking_impl: RetrievalNode.Reranking.StubImpl

# Never start the real Nx.Serving sub-tree in test — it would load the
# ~91 MB model and JIT-compile it. StubImpl (above) stands in for
# RetrievalNode.Reranking.
config :retrieval_node, reranking_serving_start: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true
