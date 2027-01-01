# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :retrieval_node,
  ecto_repos: [RetrievalNode.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

# Register the pgvector Postgrex type module for every environment. Without
# this, the `vector` OID has no encoder/decoder and `<=>` cosine comparisons
# silently misbehave (or fail at param-binding with a cryptic Postgrex error).
config :retrieval_node, RetrievalNode.Repo, types: RetrievalNode.PostgrexTypes

# Swappable subsystem implementations (behaviours defined in later phases).
# Selected at runtime via Application.get_env/2 so the two changeable seams —
# chunking (tree-sitter NIF vs pure-Elixir heuristic) and embedding (in-process
# Nx.Serving vs llama.cpp llama-server over HTTP, see runtime.exs EMBEDDING_ENDPOINT) — can be swapped per environment without
# touching call sites. `:test` overrides `chunking_impl` to keep tests NIF-free.
config :retrieval_node,
  chunking_impl: RetrievalNode.Chunking.TreeSitterImpl,
  embedding_impl: RetrievalNode.Embedding.NxServingImpl,
  reranking_impl: RetrievalNode.Reranking.NxServingImpl

# Oban ingest pipeline. `*Sync` discovery jobs (RepoSync/DriveSync/JiraSync)
# are the only ingest work left in Oban — they only ever append to
# `pending_chunks` and advance their source's cursor, then call
# `Ingest.SourceOwner.notify/1`. Chunking/embedding/upsert no longer run as
# Oban stages: `Ingest.SourceOwner` (one process per source, started under
# `Ingest.Supervisor`) is the sole writer of `chunks`, applying staged rows
# itself via `Ingest.FileIngest.apply/2` outside the queue system entirely —
# see `Ingest.SourceOwner`'s moduledoc for why a GenServer mailbox is the
# per-source serialization point instead of Oban concurrency limits.
# `sync: 3` is I/O-bound (git/HTTP), so 3 concurrent discovery jobs is plenty.
# Pruner keeps 14d of job history; Lifeline rescues jobs orphaned >20m. Repo
# pool_size is raised (dev/runtime) to num_queues + sum(limits) + buffer
# (2 queues + 4 slots = 6 here; `memory_embed: 1` embeds agent memories, see
# `Memory.EmbedWorker`).
#
# CUTOVER PRECONDITION: the retired `chunk`/`embed`/`upsert` queues are gone,
# and `Ingest.SourceOwner` drains only `raw`, `deleted` and `reembed` rows. Any
# `pending_chunks` rows left in a legacy intermediate state (a partially
# chunked/embedded row from the old pipeline) would strand once these queues
# are removed. Deploy this ONLY after the old pipeline has drained
# `pending_chunks` to just `raw`/`deleted` rows and emptied the legacy queues
# — verified empty on the dev corpus before this shipped. A fresh install has
# nothing to drain.
config :retrieval_node, Oban,
  repo: RetrievalNode.Repo,
  queues: [sync: 3, memory_embed: 1],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 14},
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(20)},
    # Cron fans out per source kind (RepoSync */15, JiraSync, PullRequestSync,
    # IssueSync and ReleaseSync hourly, DriveSync */30) via SyncScheduler, since source ids are dynamic. Only
    # active when Oban is in the supervision tree (Phase 8); disabled in :test.
    {Oban.Plugins.Cron,
     crontab: [
       {"*/15 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler, args: %{"kind" => "git"}},
       {"0 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler, args: %{"kind" => "jira"}},
       {"40 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler, args: %{"kind" => "git_prs"}},
       {"50 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler,
        args: %{"kind" => "git_issues"}},
       {"20 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler,
        args: %{"kind" => "git_releases"}},
       {"*/30 * * * *", RetrievalNode.Ingest.Workers.SyncScheduler, args: %{"kind" => "drive"}},
       {"30 4 * * *", RetrievalNode.Ingest.Workers.GraphGc}
     ]}
  ]

# Embedding serving (Bumblebee/Nx.Serving over nomic-embed-text-v1.5). `compile`
# forces a JIT pass at init (batch_size 16); batch_timeout groups concurrent
# query/indexing calls. The model emits 768-dim vectors; the impl
# Matryoshka-truncates to 384.
#
# `sequence_length` is a list of shape-bucket lengths rather than one fixed
# length: Bumblebee's tokenizer pads each input to the smallest bucket that
# fits it (`Bumblebee.Text.PreTrainedTokenizer`'s `:length` option), and
# `Nx.Serving` JIT-compiles one EXLA program per bucket (`Bumblebee.Shared.
# sequence_batch_keys/1`). A fixed 512 padded every chunk to 512 tokens
# regardless of actual length (~250ms/chunk observed), even though most chunks
# are far shorter. Bucketing means most chunks compute at 128 or 256 instead of
# always 512 — a real throughput win — at the cost of a few extra JIT passes
# (one per bucket) during boot warmup.
config :retrieval_node, RetrievalNode.Embedding.Serving,
  model: "nomic-ai/nomic-embed-text-v1.5",
  batch_size: 16,
  sequence_length: [128, 256, 512],
  batch_timeout_ms: 50

# Reranking serving (Bumblebee/Nx.Serving cross-encoder over
# cross-encoder/ms-marco-MiniLM-L-6-v2). Used only at query time, to rerank a
# handful of top-K retrieval candidates against the query. `compile` forces a
# JIT pass at init (batch_size 16).
#
# `sequence_length` buckets for the same reason as the embedding serving: most
# `{query, passage}` pairs are far shorter than the largest bucket.
#
# `batch_timeout_ms` is 10ms (tighter than the embedding serving's 50ms)
# because rerank calls arrive as one already-batched `batched_run/2` of ~50
# pairs from a single query — there is no stream of small concurrent calls to
# coalesce, and this path is on the latency-sensitive query request.
config :retrieval_node, RetrievalNode.Reranking.Serving,
  model: "cross-encoder/ms-marco-MiniLM-L-6-v2",
  batch_size: 16,
  sequence_length: [256, 512],
  batch_timeout_ms: 10

# Query-time reranking defaults OFF; callers opt in per request. `rerank_candidates`
# is the RRF candidate pool size fed into the cross-encoder — roughly the
# reranker's practical latency budget in one `batched_run/2` call. The pool is
# capped at 100 (HybridQuery's row maximum); larger values have no effect.
config :retrieval_node, rerank_default: false, rerank_candidates: 50

# Graph (entity-mention) leg of the hybrid RRF query — see HybridQuery
# moduledoc. Off by default: the leg adds query latency on every request
# whether or not it improves relevance, so callers opt in per request (the MCP
# `graph` field). `graph_leg_weight` keeps the as-yet-unproven leg from
# outvoting the tuned vector/FTS pair (weight 1.0 each) when enabled.
# `graph_leg_timeout_ms` is a safety net: a graph-leg query slower than this
# is cancelled and the request falls back to plain vector+FTS results.
config :retrieval_node, graph_leg_default: false, graph_leg_weight: 0.5, graph_leg_timeout_ms: 50

# EXLA as the global Nx default backend — without this, any tensor op NOT
# routed through the serving's own `defn_options: [compiler: EXLA]` (e.g. the
# Matryoshka truncation math in NxServingImpl) would silently run on
# Nx.BinaryBackend, 10-100x slower on the arm64 deploy target. `/healthz`'s
# `nx_backend` gate asserts this stayed set (design-build.md §4 step 2).
config :nx, default_backend: EXLA.Backend

# Configures the endpoint
config :retrieval_node, RetrievalNodeWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: RetrievalNodeWeb.ErrorHTML, json: RetrievalNodeWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: RetrievalNode.PubSub,
  live_view: [signing_salt: "EfjADv/k"]

config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Asset bundlers for the LiveView UI (the version is required)
config :esbuild,
  version: "0.25.4",
  retrieval_node: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :tailwind,
  version: "4.3.3",
  retrieval_node: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# What the app writes itself (RetrievalNode.Secrets); DATA_DIR overrides it, see
# runtime.exs.
config :retrieval_node, :data_dir, "data"

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Kept out of logged parameters (any name containing one of these). A clone url can hold
# a password.
config :phoenix, :filter_parameters, ["password", "token", "secret", "code", "url"]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
