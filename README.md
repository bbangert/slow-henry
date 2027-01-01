# RetrievalNode

A self-hosted **MCP knowledge server** that makes an organization's git repos,
resolved Jira issues, and Google Drive docs searchable by an AI assistant.

It performs **hybrid semantic search** — dense vector similarity fused with
BM25/full-text ranking via Reciprocal Rank Fusion (RRF) — over content that is
incrementally ingested, chunked, and embedded. Results and file access are
exposed to clients as **MCP tools** over HTTP.

## What it does

- **Three sources, one index:** git repos (bare mirrors, and on request the
  pull requests, issues and releases of a GitHub one), resolved Jira issues,
  and exported Drive docs are chunked and embedded into a single unified store,
  so one query ranks across all of them.
- **Hybrid retrieval:** pgvector cosine similarity (HNSW) + Postgres full-text
  search (GIN), fused with RRF (k=60). Optional `source`/`repo`/`lang` filters,
  and on GitHub documents `author`/`reviewer`/`involves`, are applied *before*
  ranking so filtered searches stay accurate.
- **Incremental ingestion:** Oban-driven pipeline (sync → chunk → embed →
  upsert) with idempotent upserts and per-source watermarks — re-runs are no-ops.
- **Local embeddings:** `nomic-embed-text-v1.5` via Bumblebee/Nx.Serving, with
  Matryoshka truncation to 384 dimensions.
- **Secrets-aware:** content is scanned (gitleaks, regex fallback) and secrets
  are redacted in-place before anything is embedded — never index a plaintext
  secret; an append-only audit log records what was found (hash only).
- **MCP tools:** `semantic_search`, `grep`, `get_file` (the files of a repository),
  `get_document` (the text of a pull request, issue, release, Jira issue or Drive
  doc), `list_releases` (a repository's releases, or those that name a pull request),
  `list_repos`, `related_code`.

## Stack

Elixir/Phoenix (API-only) · Postgres + pgvector · Oban · Bumblebee/Nx/EXLA ·
tree-sitter (code chunking) · Anubis MCP.

The first vertical slice targets all three sources thin, LAN-only, no auth.
Production is self-hosted ARM (glibc); development runs on x86-64.

## Development

Requires Elixir/OTP (see `.mise.toml`) and Postgres with the `vector` extension
(**≥ 0.5.0**, for HNSW). Then:

```sh
mix setup          # deps + create/migrate the database
mix phx.server     # start the server (MCP endpoint mounts at /mcp)
mix test           # run the suite
```

> **Dev DB:** the devcontainer installs **PostgreSQL 18 + pgvector** and runs it
> on the standard port **5432** (`.devcontainer/Dockerfile` + `setup.sh`;
> `postStartCommand` restarts it on later boots). If the DB is ever unreachable:
> `sudo pg_ctlcluster 18 main start`.

## Running it

A multi-arch container image is published for each release:
`ghcr.io/bbangert/slow-henry`. See
[deploy/README.md](deploy/README.md#container-image) for the compose file and
settings.

The server's `/settings` page shows how to connect Claude Code, VS Code and other MCP
clients to it.

## GPU embedding (optional)

By default embeddings run in-process (Bumblebee/EXLA on the CPU). Instead, they can
come from an external llama.cpp `llama-server`, typically on a GPU:

1. Build llama.cpp with the Vulkan backend and download the
   `nomic-embed-text-v1.5` f16 GGUF.
2. Start the server: `LLAMA_SERVER=/path/to/llama-server EMBED_MODEL=/path/to/model.gguf bin/embed-server`
   (optional `EMBED_DEVICE`, `PORT`; defaults to `127.0.0.1:8089`).
3. Start the app with `EMBEDDING_ENDPOINT=http://127.0.0.1:8089`. The in-process
   embedding model is then not loaded, and `/healthz` probes the server.

Texts are truncated to 512 tokens, as in-process. Vectors are interchangeable with
the in-process ones (median cosine 0.99995 measured), so no re-embed is needed. If
the server is down, embedding raises `RetrievalNode.Embedding.Unavailable`; there is
no fallback. The reranker stays in-process.

### Embedding profiles

Every chunk records the vector space it was embedded in
(`chunks.embedding_profile`: model, task prefixes, dimensions), and a vector is only
reused while that matches the configured backend. Both backends above share one
profile. Chunks stored before profiles were recorded count as that profile too, so
upgrading needs the database migration and no re-embed.

After a change to another profile (for example another in-process model), changed
files are embedded with it as they sync; run `mix rn.reembed` for the rest
(`--status` shows chunks per profile; in a release,
`RetrievalNode.Release.reembed()`). Until it finishes, search compares queries with
vectors from both spaces. If chunks are still on the old profile after the syncs
have finished, run it again; a file the new backend rejects or ingest skips keeps
its old vectors. The profile cannot tell which GGUF a llama-server has loaded, and
agent memories have no profile and are not re-embedded.

## Project plan

The build is sequenced in `.claude/plans/retrieval-node/plan.md` (10 phases,
Phase 0 scaffold → Phase 9 validation). Design rationale lives under
`.claude/plans/retrieval-node/research/`.

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).
