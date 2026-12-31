# syntax=docker/dockerfile:1
#
# Built natively per architecture (no cross-compilation or QEMU): EXLA's libxla
# and the tree-sitter NIF are architecture-specific. See deploy/README.md.

# Builder and runtime must be the same Debian release: libxla and the NIFs link
# against its glibc and libstdc++. Bump the two together.
ARG BUILDER_IMAGE=hexpm/elixir:1.20.4-erlang-29.1.2-debian-trixie-20261027-slim
ARG RUNTIME_IMAGE=debian:trixie-20261027-slim

# --- gitleaks (secret scanner used by Ingest.Scrubber) ------------------------
FROM ${RUNTIME_IMAGE} AS gitleaks
# Keep in step with .mise.toml.
ARG GITLEAKS_VERSION=8.30.1
ARG TARGETARCH
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates curl \
  && rm -rf /var/lib/apt/lists/*
WORKDIR /gitleaks
RUN set -eu; \
  case "${TARGETARCH}" in \
    amd64) arch=x64 ;; \
    arm64) arch=arm64 ;; \
    *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
  esac; \
  base="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}"; \
  asset="gitleaks_${GITLEAKS_VERSION}_linux_${arch}.tar.gz"; \
  curl -fsSL --retry 3 -O "$base/$asset"; \
  curl -fsSL --retry 3 -o checksums.txt "$base/gitleaks_${GITLEAKS_VERSION}_checksums.txt"; \
  grep "  ${asset}\$" checksums.txt | sha256sum -c -; \
  tar -xzf "$asset" gitleaks

# --- release build ------------------------------------------------------------
FROM ${BUILDER_IMAGE} AS build
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    build-essential automake autoconf pkg-config libssl-dev git curl ca-certificates \
  && rm -rf /var/lib/apt/lists/*
ENV MIX_ENV=prod LANG=C.UTF-8
WORKDIR /src
RUN mix local.hex --force && mix local.rebar --force

# Dependencies first, so source edits reuse these layers.
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
COPY config/config.exs config/prod.exs config/
RUN mix deps.compile

# tailwind 0.5 caps TLS chain depth at 2, shorter than github.com's chain, so
# its own download fails. Fetch the binary with curl to the path it expects;
# assets.setup then skips it. Keep the version in step with config/config.exs.
ARG TAILWIND_VERSION=4.3.3
ARG TARGETARCH
RUN set -eu; \
  case "${TARGETARCH}" in \
    amd64) arch=x64 ;; \
    arm64) arch=arm64 ;; \
    *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
  esac; \
  base="https://github.com/tailwindlabs/tailwindcss/releases/download/v${TAILWIND_VERSION}"; \
  asset="tailwindcss-linux-${arch}"; \
  mkdir /tmp/tailwind; \
  cd /tmp/tailwind; \
  curl -fsSL --retry 3 -O "$base/$asset"; \
  curl -fsSL --retry 3 -O "$base/sha256sums.txt"; \
  grep "  \./${asset}\$" sha256sums.txt | sha256sum -c -; \
  install -m 0755 "$asset" "/src/_build/tailwind-linux-${arch}-${TAILWIND_VERSION}"; \
  rm -rf /tmp/tailwind
RUN mix assets.setup

# Compile before assets: Tailwind scans lib/, and esbuild imports the colocated
# hooks that compilation writes.
COPY priv priv
COPY lib lib
COPY assets assets
RUN mix compile
RUN mix assets.deploy

COPY config/runtime.exs config/
COPY rel rel

# Bake the tree-sitter grammars into the release (rel/env.sh.eex points
# XDG_CACHE_HOME there). The task evaluates runtime.exs, which insists on a
# secret and a database in prod but uses neither: throwaway values, this RUN only.
RUN XDG_CACHE_HOME=/tmp/grammar-cache \
  SECRET_KEY_BASE=unused-at-build-time PGHOST=unused PGDATABASE=unused \
  mix rn.grammars.prefetch \
  && mkdir -p rel/overlays/grammar-cache \
  && cp -a /tmp/grammar-cache/. rel/overlays/grammar-cache/
RUN mix release

# --- runtime ------------------------------------------------------------------
FROM ${RUNTIME_IMAGE} AS runtime
# git, gitleaks (below) and kill are the executables the app shells out to;
# slim has no kill binary without procps (GitMirror uses it to stop a hung git).
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    libstdc++6 openssl libncurses6 locales ca-certificates git procps curl tini \
  && rm -rf /var/lib/apt/lists/* \
  && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

# Fixed uid/gid so operators can chown bind mounts and volumes to match.
RUN groupadd --gid 10001 app \
  && useradd --uid 10001 --gid 10001 --create-home --shell /usr/sbin/nologin app \
  && mkdir -p /data/git-mirrors /data/bumblebee /config \
  && chown -R app:app /data

COPY --from=gitleaks /gitleaks/gitleaks /usr/local/bin/gitleaks
COPY --from=build --chown=app:app /src/_build/prod/rel/retrieval_node /app

ENV LANG=en_US.UTF-8 \
  LANGUAGE=en_US:en \
  LC_ALL=en_US.UTF-8 \
  PHX_SERVER=true \
  PHX_HOST=localhost \
  PORT=4000 \
  GIT_MIRROR_ROOT=/data/git-mirrors \
  BUMBLEBEE_CACHE_DIR=/data/bumblebee \
  SOURCES_FILE=/config/sources.toml

USER app
WORKDIR /app
VOLUME ["/data"]
EXPOSE 4000

# The port opens only after the models are loaded, and the first boot downloads
# ~700 MB of them, hence the long start period.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20m --retries=3 \
  CMD curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/healthz" || exit 1

# -g: signal the whole process group, so a stop during migrations is not
# swallowed by the waiting shell.
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/app/bin/docker-entrypoint"]
CMD ["start"]
