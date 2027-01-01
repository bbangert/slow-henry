# retrieval_node: production deploy

Two ways to run it: the [container image](#container-image) (amd64 and arm64),
or a release tarball built on a self-hosted arm64 box, described next.

## Release tarball (self-hosted arm64)

Production target is a self-hosted **aarch64 (ARM64), glibc** Linux host.
There is no Erlang distribution / peer nodes in v1 — the release runs as a
single BEAM node (`RELEASE_DISTRIBUTION=none`, see `rel/env.sh.eex`). Never
cross-build: the tree-sitter NIF and EXLA's `.so` are architecture-specific
and must be compiled on the box that will run them.

## One-time host setup

```
sudo RETRIEVAL_NODE_DB_PASSWORD='...' deploy/setup_postgres.sh
```

This adds the PGDG apt repo, installs `postgresql-18` + the `pgvector`
package, creates the `retrieval_node` system user, the app database/role,
`/var/lib/retrieval_node` and its `git-mirrors` (owned by that user), and installs the
nightly backup script to `/usr/local/bin/retrieval_node-backup.sh`.

`CREATE EXTENSION vector` is **not** run by this script — it's applied by
Ecto migrations (`bin/retrieval_node eval "RetrievalNode.Release.migrate()"`
or `mix ecto.migrate` in dev), so the extension's presence stays in sync with
migration history instead of drifting from an out-of-band step.

Copy the unit files in and enable them:

```
sudo cp deploy/retrieval_node.service /etc/systemd/system/
sudo cp deploy/retrieval_node-backup.service deploy/retrieval_node-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now retrieval_node-backup.timer
# retrieval_node.service itself is started by scripts/deploy.sh's first run
```

### Production env file — `/etc/retrieval_node/env`

Root-owned, `0600`, referenced by `retrieval_node.service` via
`EnvironmentFile=-/etc/retrieval_node/env` (kept out of the unit file, which
is world-readable via `systemctl cat`):

```
DATABASE_URL=ecto://retrieval_node:PASSWORD@localhost:5432/retrieval_node_prod
SECRET_KEY_BASE=<mix phx.gen.secret output>
PHX_HOST=retrieval.internal.example.com
PORT=4000
PHX_SERVER=true
# Only needed to override the grammar cache baked into the release
# (rel/env.sh.eex defaults to $RELEASE_ROOT/grammar-cache):
# XDG_CACHE_HOME=/some/persistent/path
# Only needed if git mirrors live somewhere other than the default:
# GIT_MIRROR_ROOT=/var/lib/retrieval_node/git-mirrors
# Only needed to keep the app's own files (secrets.toml) elsewhere: a directory
# the service user can write to, not under /home, /usr or /etc. Pass the same
# DATA_DIR to setup_postgres.sh:
# DATA_DIR=/var/lib/retrieval_node
```

`POOL_SIZE` and `ECTO_IPV6` are also read from this file if you need to
override their defaults (see `config/runtime.exs`).

### Backup destination — `/etc/retrieval_node/backup-env`

Optional, read by `retrieval_node-backup.service`:

```
BACKUP_DIR=/mnt/nvme/retrieval_node-backups
BACKUP_RETENTION_DAYS=14
```

## Build -> deploy flow

Run on the arm64 production/build box, as a non-root deploy user with a
checkout of the tagged commit:

```
scripts/build_arm64.sh
# ... prints the release tarball path, e.g.
#   _build/prod/retrieval_node-0.1.0.tar.gz

sudo scripts/deploy.sh _build/prod/retrieval_node-0.1.0.tar.gz
```

`build_arm64.sh`:
1. Hard-fails if not run on `aarch64`, or if glibc is older than 2.31.
2. `mix deps.get --only prod` + `mix compile` (`MIX_ENV=prod`) — this is
   where the tree-sitter NIF actually compiles via `cargo build` on-device.
3. Verifies the tree-sitter NIF `.so` and EXLA's `.so` are ARM aarch64 ELF
   (`file` command) — hard-fails on any x86-64 hit, which usually means a
   stale `_build/`/`deps/` directory leaked in from a dev machine.
4. Runs `mix rn.grammars.prefetch` to compile the tree-sitter grammar cache
   for the fixed language allowlist.
5. Copies that cache into `rel/overlays/grammar-cache` so `mix release`
   bakes it into the tarball (a fresh host boots correctly with no external
   cache directory required).
6. `mix release --overwrite`, then re-verifies `beam.smp` inside the
   assembled release is ARM aarch64 ELF.

`deploy.sh`:
1. Unpacks the tarball to `/opt/retrieval_node/releases/<timestamp>/`.
2. Sources `/etc/retrieval_node/env` (same file the systemd unit loads via
   `EnvironmentFile=`) and runs
   `bin/retrieval_node eval "RetrievalNode.Release.migrate()"` directly
   against the *new* release's own binary in
   `/opt/retrieval_node/releases/<timestamp>/` — **not** via the `current`
   symlink, which still points at the *old* release (and stays bound to the
   port; nothing has restarted yet). This is the standard mix-release
   migration order. It's safe for additive migrations (new columns/tables/
   indexes the old code ignores); migrations that drop/rename columns the
   old code still reads need a maintenance window instead of a plain
   deploy. If migration fails, the script aborts **before** repointing
   `current` or restarting the service, so the old release keeps running
   completely untouched — no symlink change to undo.
3. Only once migrations succeed: atomically repoints `/opt/retrieval_node/current`
   (`ln -sfn`) at the new release.
4. `systemctl restart retrieval_node`.
5. Polls `http://localhost:4000/healthz` until it returns 200 or the
   60s timeout is hit (nonzero exit + a `journalctl -u retrieval_node`
   hint on timeout — by this point `current` already points at the new
   release and the service was already restarted, so roll back by
   repointing `/opt/retrieval_node/current` at the prior release timestamp
   under `/opt/retrieval_node/releases/` and restarting again).

## Disk layout

- `/opt/retrieval_node/releases/<timestamp>/` — extracted release tarballs.
- `/opt/retrieval_node/current` — symlink to the active release, flipped by
  `scripts/deploy.sh`.
- `/var/lib/retrieval_node/` (`DATA_DIR`): the app's own data. `secrets.toml`
  here holds the credentials it was given while running, readable only by the
  service user. It is not encrypted, so mind where backups of it go. Hosts set up
  before the script created this directory have it owned by root: run
  `sudo chown retrieval_node:retrieval_node /var/lib/retrieval_node` once.
- `/var/lib/retrieval_node/git-mirrors/` — bare git mirrors
  (`lib/retrieval_node/ingest/git_mirror.ex`), owned by the `retrieval_node`
  service user, created by `deploy/setup_postgres.sh`.
- `/var/lib/postgresql/18/main/` — standard OS-package Postgres data dir,
  untouched by app deploys.

## Dev (x86-64) deltas

Dev runs from the checked-out working tree, not a release:

- **No ELF verification step.** Both the tree-sitter NIF and EXLA's `xla`
  dep have first-class x86_64-linux-gnu precompiled binaries, so
  `mix deps.get && mix compile` just works — the `file`-command gate in
  `scripts/build_arm64.sh` only exists for the arm64 cross-build risk, which
  doesn't apply when the host is the only arch it will ever run on.
- **`mix phx.server`** directly for iteration — no `mix release`, no
  systemd unit, no `/opt/retrieval_node` disk layout.
- **Grammar cache** uses the default `~/.cache/tree-sitter-language-pack/`
  (`XDG_CACHE_HOME` is left unset; there's no release-packaging step that
  needs a pinned path). `mix rn.grammars.prefetch` can still be run once
  locally, or left to lazy on-demand compilation — dev tolerates an
  occasional first-use pause that would be unacceptable in prod.
- **Postgres**: this devcontainer runs Postgres on a non-default port —
  pass `PGPORT=5433 mix ...` (or whatever the container currently uses; see
  `config/dev.exs`) rather than the prod-default 5432.
- **No `EnvironmentFile`/`/etc/retrieval_node` secrets** — dev reads
  `config/dev.exs` (hardcoded dev `secret_key_base`, etc.) instead.

## Container image

`ghcr.io/bbangert/slow-henry`, built for linux/amd64 and linux/arm64 by
`.github/workflows/release.yml`.

### Cutting a release

1. Bump `version:` in `mix.exs` and merge it.
2. Tag that commit and push the tag:

   ```
   git tag v0.1.0
   git push origin v0.1.0
   ```

The workflow fails if the tag and `mix.exs` disagree. Otherwise it builds and
smoke-tests both architectures, then publishes `0.1.0`, `0.1` and `latest`.
Pull requests that touch image inputs run the same build and smoke test without
publishing. A new GHCR package starts out private: make it public once in the
package settings, or `docker login ghcr.io` before pulling.

### Running

With Postgres included:

```
cd deploy
cp ../sources.example.toml sources.toml   # then edit it
docker compose up -d
```

Create `sources.toml` before the first `up`: Docker makes a directory in place
of a missing bind-mounted file.

Against your own Postgres (with the `vector` extension available, >= 0.5.0, and
a role allowed to create it):

```
docker run -d -p 127.0.0.1:4000:4000 \
  -e DATABASE_URL=ecto://USER:PASSWORD@HOST/DATABASE \
  -v retrieval-data:/data \
  -v "$PWD/sources.toml:/config/sources.toml:ro" \
  ghcr.io/bbangert/slow-henry:latest
```

Every start runs the migrations, applies `sources.toml` if present, then starts
the server. A failure in either step stops the container before the server
starts. There is no authentication: publish the port only on a network you
trust.

### Changing the sources

The running server applies `sources.toml` within about 20 seconds after it was
changed: no restart is needed. A source that is no longer listed is deactivated and
keeps what was indexed. A file that is missing, invalid or lists no source changes
nothing: the reason is in the log and on the Sources page, and the sources stay as
they are until the file is fixed. (On a *start*, an invalid file stops the container.)

Mount the **directory** for this, as `./config:/config:ro` with the file in it. With
the file itself mounted, the container keeps seeing the old one when an editor saves
by replacing it, as most do, until it is restarted.

Outside the container, set `SOURCES_FILE` to have the server apply the file.
Otherwise apply it yourself.

### Editing the sources in the browser

"Edit sources" on the Sources page adds, changes and removes what the file lists,
shows what would change, then writes the file and applies it at once. Drive and the last
Jira project can only be switched off, as the file has no say about them once it lists
none. **The comments in the file are lost**, and an
URL with a password is shown without it. The page is read-only unless two things are
set up:

1. `SETTINGS_WRITABLE=true`, as for the [settings page](#settings-page).
2. A file the server may replace. Either mount nothing at `/config/sources.toml`: the
   file is then `/data/sources.toml`, on the data volume, and the page creates it when
   there is none. To start from yours, which must be readable by all users:

   ```
   docker compose cp sources.toml app:/data/sources.toml
   ```

   then remove its line from `volumes` and run `docker compose up -d`. Or mount its
   **directory**, writable by uid 10001: `./config:/config`. A file mounted by itself,
   or `:ro`, can't be saved: the page says so.

**There is no login**, so whoever can reach the port can then also choose what is
indexed: remove your repositories, or add any the server can reach over `https://`.
That includes private GitHub repositories its token or GitHub App can read, which
become searchable, and hosts on its own network, with the error of a failed clone shown
on the Sources page. The same goes for every Jira project, Drive folder and Doc the
connected accounts can read, and label filters can be removed. An added URL can't be a local path or hold a password. Keep the
file mounted `:ro` to allow changes of credentials only.

### What is in the image

The release under `/app` with its tree-sitter grammars, `git`, `gitleaks`,
`curl` and `tini`. It runs as user `app` (uid and gid 10001). The models are
**not** included: the first boot downloads about 700 MB into `/data`, and the
port opens only once they are loaded, so allow several minutes. The built-in
healthcheck (`/healthz`) has a 20 minute start period.

### Environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `DATABASE_URL` | (required) | Or `PGHOST` + `PGDATABASE` (with `PGUSER`, `PGPASSWORD`, `PGPORT`), which take the password as-is; in the URL, percent-encode any `/`, `@`, `:` or `#` in it. |
| `SECRET_KEY_BASE` | generated | Generated on first boot and kept in `/data/secret_key_base`. |
| `PHX_HOST` | `localhost` | Host name clients use to reach the server. |
| `DATA_DIR` | `/data` | What the app writes itself: the generated secret, `secrets.toml`, and `sources.toml` unless it is mounted. |
| `PORT` | `4000` | HTTP port inside the container. |
| `SOURCES_FILE` | `/config/sources.toml`, or `/data/sources.toml` when nothing is mounted there | Applied on every start, and when it [changes](#changing-the-sources). |
| `SKIP_MIGRATIONS` | unset | `true` or `1` to not migrate on start. |
| `EMBEDDING_ENDPOINT` | unset | External llama-server for embeddings. |
| `SETTINGS_WRITABLE` | unset (read-only) | `true` to allow changes on the [settings page](#settings-page), and of the [sources](#editing-the-sources-in-the-browser) if the file is writable, to anyone who can open them. |
| `JIRA_BASE_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN` | unset | Jira Cloud (`https://you.atlassian.net`), instead of the settings page; all three are needed. |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REFRESH_TOKEN` | unset | Google Drive; the last one can come from the settings page. See [below](#connecting-a-google-account). |
| `DRIVE_ACCESS_TOKEN` | unset | Static Drive token instead of the three above; expires after about an hour. |
| `GITHUB_TOKEN` | unset | Token for private GitHub repositories and for pull requests, issues and releases; see [below](#private-repositories). |
| `GITHUB_CLIENT_ID` | unset | Client id of a GitHub App to connect on the settings page instead; see [below](#private-repositories). |
| `POOL_SIZE`, `ECTO_IPV6` | `20`, unset | Database connection settings. |
| `GIT_MIRROR_ROOT` | `/data/git-mirrors` | Bare git mirrors. |
| `BUMBLEBEE_CACHE_DIR` | `/data/bumblebee` | Downloaded models. |

A blank variable counts as unset.

### Settings page

`/settings` shows which services are connected, whether the embedding backend
answers, and how much of the index uses the current embedding profile. It is
**read-only** unless `SETTINGS_WRITABLE=true` is set.

When it is, Jira can be connected there: enter the site, your Atlassian account's
email and an
[API token](https://id.atlassian.com/manage-profile/security/api-tokens), with or
without scopes (`read:jira-user` and `read:jira-work`). They are checked with
Jira, then kept in `/data/secrets.toml` and used from the next sync on, without a
restart, also once the variable is removed again. Variables in the environment
win (except for GitHub, see below), and can't be changed there.

Google Drive and GitHub are connected there too, once their client is set: see
[Google](#connecting-a-google-account) and [GitHub](#github).

**There is no login**, so setting it lets anyone who can reach the port replace or
remove the credentials stored there: Jira and Drive sources then index another site
or account, private GitHub repositories are read with another account, or they stop
syncing. Nobody can read them back. The page is plain HTTP though, so a token typed
there can be seen by whoever can watch the network on the way: connect from the
same machine, through an SSH tunnel or a TLS proxy, or use the variables. Unless
only people you trust can reach the port, remove the variable and restart once
everything is connected.

### Jira and Drive

Declare them in `sources.toml` next to the git repos (see
`sources.example.toml`), and connect them on the [settings page](#settings-page)
or set the variables above. An entry whose credentials
are missing does not stop the boot: its syncs are cancelled with a warning that
names the variables.

`JIRA_API_TOKEN` can be a token with scopes (`read:jira-work` is the one syncs
need). Atlassian accepts those only on its gateway, so set `JIRA_BASE_URL` to
`https://api.atlassian.com/ex/jira/CLOUD_ID` (the id is in
`https://you.atlassian.net/_edge/tenant_info`). Issues then carry no link to your
site.

A Jira source indexes the project's issues in the Done status category, as
markdown with their type, status and resolution. `assignee`, `reporter` and
`parent` add those to a project; changing one fetches its issues again. A sync
run reads at most 50 pages (up to 5,000 issues) and the next one continues, so
a large project fills in over several hours. Only issues with a resolution date
are picked up after the first pass.

Syncs never remove an issue. One that is reopened, moved or deleted in Jira
keeps what was indexed, names included, even after a field is turned off. When
another Jira site or user is connected, the projects are fetched from the start.
Its issues replace those of the old site that have the same key; the others stay.

The file deactivates Jira (or Drive) sources it does not list only while it has
a `[[jira]]` (or `[drive]`) table. Sources registered earlier by `mix rn.seed`
are otherwise left alone; to stop the last one, keep its table with
`active = false`.

`[drive]` says which Google Docs are indexed: the account's own (`my_drive`, on
by default), those shared directly with it (`shared_with_me`) and everything in
the shared drives and folders listed in `include`. The first sync indexes all of
them; after that a sync every 30 minutes follows the changes, and once a day
everything in scope is checked again. That daily pass is what notices a folder
moved into or out of an included one. Narrowing the scope removes what left it
from the index. Only Google Docs are read, not Sheets, Slides or PDFs, and Drive
refuses to export a Doc over 10 MB: it is logged and skipped.

#### Label filters

With `[[drive.include_labels]]` tables, only Docs in scope that also pass every
one of these filters on a [Drive label](https://support.google.com/a/answer/9292382)
are indexed:

```toml
[[drive.include_labels]]
label = "Classification"           # the label's title
values = ["Public", "Internal"]    # choices that pass
unlabeled = true                   # so do Docs without the label (default false)
```

A Doc passes when every choice selected on the label is in `values`. It doesn't
when the label has no choice selected, or when Google won't show the account the
Doc's labels. `values` are choices of the label's first selection field,
disabled ones included because Docs keep them. Names match in any case.

Filters need the **Drive Labels API** enabled next to the Drive API, and a
refresh token granted the `drive.labels.readonly` scope too. A token from before
doesn't have it: [connect again](#connecting-a-google-account) before adding the first filter. If the
labels can't be read, or a filter names a label or choice that isn't there (it was
renamed, or the label disabled) or several labels with that title, syncs are cancelled with a warning until that is
fixed: nothing is added, and **nothing is removed** either.

Adding or changing a filter checks everything in scope again and removes what no
longer passes. A label put on a Doc later takes effect at the latest with the
daily pass: Google doesn't document whether its change feed reports it. Until
then the Doc stays searchable.

#### Coming from [[drive]] folder tables

Until this release Drive was declared as `[[drive]]` tables with a `folder`,
which did not restrict anything. That form is now an error that stops the
container from starting, and the old release doesn't know the new form: stop the
container, replace those tables with one `[drive]`, then start the new image. On
a tarball install, apply the file after the upgrade with `bin/retrieval_node eval
"RetrievalNode.Release.apply_sources()"`. The existing Drive source is converted in place and keeps
its chunks for now. Its next sync is a full pass: every Doc in scope is exported again
(once, reusing the embeddings of text that didn't change), and Docs that are
indexed but out of the declared scope are removed. So declare the scope you
want before the first start.

If several Drive sources were registered, one is converted: the oldest active one
whose policy isn't `deny`, else an inactive one, else a denied one, which stays
denied. The others are deactivated, and the start-up output names those that were
active. Their chunks are kept and stay searchable. If the file has no `[drive]`, an old Drive source is left as
it is but no longer syncs, and each sync logs a warning that says so.

To go back to the previous release, remove `[drive]` and declare no `[[drive]]`
either, which would register a second source. The converted one then syncs as
before, without a scope, until `[drive]` is back.

#### Connecting a Google account

1. In the Google Cloud console, enable the Drive API (and the Drive Labels API
   if you use label filters), set up the OAuth consent
   screen and create an OAuth client of type **Desktop app**. Use an *Internal*
   audience, or publish the app: refresh tokens of an external app left in
   *Testing* expire after 7 days.
2. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` (and `SETTINGS_WRITABLE=true`,
   see [Settings page](#settings-page)) and start the server.
3. On `/settings`, press **Connect** under Google Drive, open Google's page and
   allow access.

Google then sends the browser to `http://localhost:<PORT>/google/callback`: it
accepts only the browser's own machine for a Desktop app. If the browser runs on the
same machine and has the settings page open at `localhost`, you are done. Otherwise
that page doesn't load, or says that you are not connected yet: copy its whole address
from the address bar and paste it in the form on the settings page, within ten
minutes. Never give that address to anyone: whoever started the sign-in could connect
your account with it.
Only the browser you pressed **Connect** in can finish it.

Connecting another account replaces what is indexed: its Docs in scope are added by
the next sync, and the Docs it can't see are removed.

The refresh token is kept in `/data/secrets.toml`. Access is read-only, to Drive
and to its labels. **Disconnect** removes the token from the server; to also revoke
it, remove the app from your
[Google account's connections](https://myaccount.google.com/connections).

To do without the settings page, set a refresh token obtained elsewhere for the
same client as `GOOGLE_REFRESH_TOKEN`. It wins over the stored one. It needs the
scope `https://www.googleapis.com/auth/drive.readonly`, and for label filters
`https://www.googleapis.com/auth/drive.labels.readonly`.

### Volumes

- `/data`: mirrors, models, the generated secret, `sources.toml` unless it is
  mounted, and `secrets.toml`, the credentials stored by the app (mode 0600, not
  encrypted). A bind mount here
  must be writable by uid 10001.
- `/config/sources.toml`: the source list, read-only. Mount its directory to
  [change it](#changing-the-sources) without a restart, or keep it in `/data` to
  [edit it in the browser](#editing-the-sources-in-the-browser).

Postgres holds the index and is backed up separately.

### One-off commands

```
docker compose exec app bin/docker-entrypoint eval 'RetrievalNode.Release.apply_sources()'
```

After a change of embedding profile (see the project README), queue the re-embed
the same way, with `RetrievalNode.Release.reembed()`; the running server does the
work, and `RetrievalNode.Release.reembed_status()` shows progress.

Go through `bin/docker-entrypoint` so the generated secret is loaded. Release
`remote` and `rpc` do not work: Erlang distribution is disabled.

### After a change of the chunker or the secret scan

A sync skips files that didn't change, so already indexed content keeps its old
chunks until it is re-chunked. When a release changes the chunker, or what is
scanned for secrets, run this once, with the server up:

```
docker compose exec app bin/docker-entrypoint eval 'RetrievalNode.Release.rechunk()'
```

On the tarball install it is `bin/retrieval_node eval
"RetrievalNode.Release.rechunk()"`, with `/etc/retrieval_node/env` loaded. It
only enqueues syncs, which the server works through while search keeps
answering. A source it lists as busy had a sync running: run it again later.
A Drive document it can't export keeps its old chunks and is logged, and one
that no longer passes your label filters is removed. A job that keeps failing is
discarded after 5 attempts, and one without credentials or with label filters
that can't be resolved is cancelled: run it again once the cause is fixed.

### Private repositories

#### GitHub

Use `https://github.com/...` URLs in `sources.toml`, and give the server either a
token or a GitHub App.

**A token.** Set `GITHUB_TOKEN`. A
fine-grained personal access token needs read-only **Contents** on the
repositories (for an organization's, choose the organization as the resource
owner); a classic one needs the `repo` scope. Public repositories are still
fetched without it.

`git` gets the token through its environment: it is not written to the mirrors,
passed on a command line or logged. Only `github.com` is covered, not GitHub
Enterprise Server. When set, it replaces any credential helper `git` itself has
for github.com. A password written in a source's URL, a `.netrc` entry or a
configured `http.extraHeader` still wins over it.

To index merged pull requests, set `pull_requests = true` on the `[[git]]` table;
to index issues, open and closed, set `issues = true`. Either needs the token (or
the App below) even for a public repository, and a fine-grained token, or the App,
also needs read-only **Pull requests** or **Issues** on a private one. Each is synced hourly, through GitHub's
GraphQL API. The first sync reads the whole history: 8 pull requests or issues at a
time, 480 per run, then the job continues where it stopped. A rate limit makes it
wait. Of each, the first 100 comments, 50 reviews, 20 labels and 10 assignees are
indexed, but not the comments on lines of the diff. After the option is turned off,
the next sync removes them from the index. (Remove a `max_age` too if none of these
options, `releases` included, is left: alone it is an error.)

An issue deleted on GitHub, moved to another repository or turned into a discussion
stays in the index, unless it gets too old for `max_age`. To drop such issues, turn
`issues` off, let the sync run, and turn it on again.

To index the published releases, pre-releases included, set `releases = true`. That
needs the token or the App too, with nothing more than **Contents**. Each is indexed with its
notes and, from the git history since the releases before it, the titles of its pull
requests and other commits, up to 300 (for the first release, of the whole history).
They are synced hourly: all are listed, up to 3,000, and only those that changed are
read again. One edited or deleted on GitHub is
changed in or removed from the index, and all are removed when the option is turned
off.

More options:

| Option | Effect |
| --- | --- |
| `open_pull_requests = true` | Also indexes the open pull requests, drafts included, named `PR #12 [open]`. Once merged, one is replaced by its merged version; closed without a merge, it is removed. Needs `pull_requests`. |
| `bot_pull_requests = true` | Also the open ones that bots opened (Dependabot, Renovate). Needs `open_pull_requests`. Merged ones are indexed either way. |
| `max_age = "2y"` | Only pull requests merged, issues closed and releases published in the last 2 years, and open pull requests and issues updated in them. A number from 1 to 999 and `d`, `w`, `m` or `y`. What gets older is removed by the hourly sync. The code is not limited. |

Letting in more (an option turned on, a longer `max_age` or none) makes the next
sync read the history again, back to `max_age`; what is indexed already is not
embedded again. Letting in less removes documents; only a first read that is still
unfinished starts over.

`GITHUB_TOKEN` is read at startup, so restart the server to change it. A repository
the token can't read fails its syncs with a warning that names the repository; the
error is also on the `RepoSync`, `PullRequestSync`, `IssueSync` or `ReleaseSync` job.
Fine-grained tokens can expire: note the date.

**A GitHub App**, which needs no token to renew by hand:

1. [Register an App](https://github.com/settings/apps/new) (or one of your
   organization). Turn its webhook off, **enable the device flow**, and give it
   read-only **Contents** on repositories, and **Pull requests** and **Issues** to
   index those. No client secret or private key is needed.
2. Install it on the repositories to index.
3. Set `GITHUB_CLIENT_ID` to the App's client id (and `SETTINGS_WRITABLE=true`, see
   [Settings page](#settings-page)) and start the server.
4. On `/settings`, press **Connect** under GitHub and enter the code shown there on
   <https://github.com/login/device>. Never enter a code that somebody
   sent you: it would connect your account to their server.

The server can then read what both the App and your account can. It wins over
`GITHUB_TOKEN`, which is only used while the App has no valid token: they expired and
can't be renewed, or `/data/secrets.toml` can't be read. If you revoke the App on GitHub, press **Disconnect** too: the server
goes on with the token it has for up to 8 hours, and doesn't use `GITHUB_TOKEN`
meanwhile. GitHub replaces the App's tokens every 8 hours and the old ones stop
working, so don't share `/data/secrets.toml` between two servers, or restore an old
copy of it: connect again instead. Give the container time to stop too, in case it is
storing new ones (`stop_grace_period: 1m` in `compose.yaml`). Unused for 6 months, they expire. **Disconnect** removes them from the
server; to also revoke them, use your
[authorized GitHub Apps](https://github.com/settings/apps/authorizations).

#### Other hosts

`git` uses whatever you give it. For HTTPS, mount a git config and a credential
file:

```
# gitconfig
[credential]
	helper = store --file=/config/git-credentials
```

```
# compose volumes
- ./gitconfig:/home/app/.gitconfig:ro
- ./git-credentials:/config/git-credentials:ro
```

`git-credentials` holds lines like `https://USER:TOKEN@git.example.com` and must be
readable by uid 10001. `ssh://` URLs do not work: the image has no ssh client.
