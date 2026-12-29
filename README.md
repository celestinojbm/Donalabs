# DonaLabs

**Personal AI infrastructure & shared services platform.**

DonaLabs is not a product. It is a reusable, self-hosted platform that provides
shared services — password management, scheduling, analytics, design, automation,
media tooling, and an AI interface — for all of my current and future projects
(Dona and beyond). Everything is defined as code, version-pinned, persisted,
health-checked, backed up, and ready to be consumed by other projects.

---

## Services

| Service | Role | Local URL (default) | Internal address (on `donalabs_edge`) |
|---|---|---|---|
| **Vaultwarden** | Password & secrets manager (Bitwarden-compatible) | http://localhost:8200 | `http://vaultwarden:80` |
| **Cal.com** | Scheduling — bookings, calls, demos | http://localhost:3000 | `http://calcom:3000` |
| **Plausible** | Privacy-friendly web analytics | http://localhost:8210 | `http://plausible:8000` |
| **Penpot** | Collaborative design & prototyping | http://localhost:9001 | `http://penpot-frontend:8080` |
| **n8n** | Workflow automation | http://localhost:5678 | `http://n8n:5678` |
| **Open WebUI** | Unified AI chat interface | http://localhost:3001 | `http://open-webui:8080` |
| **yt-dlp** | Media utility (CLI, on demand) | — (`./services/ytdlp/ytdlp.sh`) | — |

Each service has its own detailed guide under [`services/<name>/README.md`](services/).

---

## Quick start

```bash
# 0. Check this host can run the stack (read-only: Docker, Compose, RAM, disk, ports, tools)
./scripts/preflight.sh

# 1. Generate the environment file and all secrets
./scripts/generate-secrets.sh          # creates .env from .env.example, fills secrets

# 2. (Optional) review non-secret settings — ports, domains, feature flags
$EDITOR .env

# 3. Start everything (creates the shared network, pulls images, starts services)
./start.sh

# 4. Check health
./scripts/health.sh
```

First boot pulls several GB of images and Cal.com/Plausible run database
migrations, so the first `health.sh` may take a couple of minutes to go green.

Then open the URLs above and create your first account in each service. See each
service README for the first-run steps (most default to open signup for the first
account, which you should lock down afterwards).

**Requirements:** Docker Engine 24+ and the Docker Compose plugin 2.20+ (the root
`docker-compose.yml` uses `include:`), 8 GB RAM minimum (16 GB comfortable), a
60 GB+ disk wherever Docker writes (its data root and, with the containerd image
store, the default on a fresh Engine 29+, `/var/lib/containerd`, where the images
go: ~27 GB alone; 100 GB+ once backups accumulate), plus `bash` 4+, `openssl` and
`curl` for the scripts. See
[docs/operational-readiness.md §9](docs/operational-readiness.md).
`./scripts/preflight.sh` checks all of this, and that no other program or
container holds the ports the services publish (`BIND_ADDR` and the
`*_HOST_PORT` in `.env`, or their defaults), and exits 1 if something falls short.
After editing them in `.env`, run it again before `./start.sh`.

---

## Architecture at a glance

- **Modular stacks, one orchestrator.** Every service is a self-contained stack
  under `services/<name>/docker-compose.yml`. The root `docker-compose.yml` pulls
  them together with Compose `include:`, so you can run one service or all of them.
- **Shared network for consumption.** App-facing containers join an external
  bridge network, **`donalabs_edge`**. Other projects attach to this network to
  reach these services by name. Databases stay on private per-service networks and
  never touch the edge.
- **Isolated, version-matched databases.** Cal.com, Plausible, Penpot and n8n each
  get their own database (Postgres / ClickHouse / Valkey) pinned to the version
  the upstream project targets. Vaultwarden and Open WebUI use their built-in
  SQLite (with a documented Postgres upgrade path).
- **Single source of truth.** All configuration lives in the root `.env`
  (documented by `.env.example`). Secrets are generated locally and never committed.
  The helper scripts read `.env` the way Docker Compose does (CRLF endings,
  `export KEY=`, indentation, `KEY=value # comment`, quotes and their escapes),
  so `backup.sh`/`restore.sh` act on the same values the containers run with.
  `${VAR}` interpolation inside `.env` values is not supported by the scripts.
- **Safe defaults.** Published ports bind to `127.0.0.1` only; expose services
  publicly through the optional **Caddy** reverse proxy (automatic HTTPS).

Full rationale and trade-offs: [`docs/architecture.md`](docs/architecture.md).

---

## Repository structure

```
donalabs/
├── services/
│   ├── vaultwarden/      # password/secrets manager
│   ├── calcom/           # scheduling
│   ├── plausible/        # analytics (+ clickhouse/ config overrides)
│   ├── penpot/           # design
│   ├── ytdlp/            # media utility (Dockerfile + safe wrapper)
│   ├── n8n/              # automation
│   └── open-webui/       # AI interface
│   (each has its own docker-compose.yml and README.md)
├── design-system/        # UI library, showcase, and the Donalabs landing
├── proxy/                # optional Caddy reverse proxy (HTTPS)
├── scripts/             # generate-secrets, health, verify-stack, restore, signups, proxy, lib, ...
├── tests/               # script tests (run.sh, *.test.sh, fakes/docker, fakes/crontab)
├── backups/             # timestamped backups (git-ignored)
├── docs/                # architecture, consuming, security
├── .github/workflows/    # CI: ci.yml (entry + "CI OK" gate), design-system.yml, infra.yml
├── .env.example         # the configuration contract
├── docker-compose.yml   # root orchestration (Compose include)
├── start.sh  stop.sh  update.sh  backup.sh
└── README.md
```

---

## Operations

| Task | Command |
|---|---|
| Check the host (read-only) | `./scripts/preflight.sh` (Docker 24+, Compose 2.20+, RAM, disk for Docker data and images, free host ports, bash 4+, openssl, curl; exit 1 on a failure, warnings only print) |
| Start all (or a subset) | `./start.sh` · `./start.sh n8n vaultwarden` (refuses a `.env` that still holds a `GENERATE` placeholder; `update.sh` too) |
| Stop (keep data) | `./stop.sh` · `./stop.sh --down` (remove containers, keep volumes; refuses `-v`/`--volumes`) |
| Update to pinned tags | `./update.sh` (backs up first, then pulls + recreates; Open WebUI is only updated with a pinned `OPENWEBUI_IMAGE_TAG` and a fresh consistent backup of its volume, see its README) |
| Back up | `./backup.sh` · `--consistent` (brief downtime, crash-consistent) · `--allow-partial` (subset of the stack) |
| Schedule backups (cron) | `./scripts/backup-cron.sh install` (03:00 daily) · `--schedule "0 2 * * *"` · `status` · `remove` |
| Restore | `./scripts/restore.sh backups/<timestamp>` · `--allow-incomplete` (restore what an incomplete backup has) · `--ignore-key-mismatch` (restore although `.env` keys differ from the backup's) · `RESTORE_KEEP_PREVIOUS=N` (old database copies kept, default 2, 1–9999) · `RESTORE_CONFIRM_TIMEOUT=S` (seconds to wait for `yes`, default 600) |
| Seal a backup for off-host storage | `./scripts/backup-seal.sh keygen` (once: passphrase file) · `seal backups/<timestamp>` · `seal --latest` (newest complete one) · `verify FILE` · `unseal FILE` (back into `backups/`, ready for `restore.sh`) |
| Health check | `./scripts/health.sh` (exit 1 if an endpoint does not answer, or an always-on container is stopped, missing, unhealthy or restarting, including those with no endpoint, such as Penpot's exporter) |
| Verify the wiring (read-only) | `./scripts/verify-stack.sh` (exit 1 if a running container is not on exactly its declared networks, an outside container is on a private one, a declared volume is not mounted, or a service does not answer n8n by name; expects the whole stack; also prints one `docker stats` sample) |
| Close / check signups | `./scripts/signups.sh lock` · `status` (exit 2 if any is open) · `unlock <service>` |
| Reverse proxy (HTTPS) | `./scripts/proxy.sh check` (checks the `CADDY_*` domains, bind address, email, public URLs and, for public n8n/Penpot, Secure session cookies and `N8N_PROTOCOL=https` in `.env`) · `up` (checks first; `--force` to skip) · `down` · `validate` |
| Create shared network | `./scripts/init-network.sh` (also done by `start.sh`) |

To **upgrade** a service, bump its `*_IMAGE_TAG` in `.env`, review the upstream
release notes, then run `./update.sh <service>`. Caddy is a separate project that
`update.sh` does not touch: bump `CADDY_IMAGE_TAG`, then run `./scripts/proxy.sh up`.

`health.sh` also measures free disk space: under 10 GB, where Docker writes or
where `backups/` is, it warns; under 2 GB on a Docker disk it exits 1.

### Backups

`./backup.sh` writes a timestamped folder under `backups/` containing logical
`pg_dump`s of every Postgres database, `tar.gz` snapshots of each data volume
(Vaultwarden, Open WebUI, n8n, Penpot assets, Plausible app data, ClickHouse
events), and a copy of `.env` (which holds the encryption keys required to read
the restored data — **keep backups private**). Each folder is readable only by
the user who ran the backup (mode 0700; older 0755 ones are closed on the next
run), so whatever copies them off-host must run as that user or root. Run it
always as the same user: retention skips, with a warning, folders it cannot open
(e.g. from a one-off `sudo ./backup.sh`). Old backups beyond
`BACKUP_RETENTION` (default 7, integer ≥ 1) are pruned.

A backup is **complete** only if every database and volume was captured.
If a container is not running, a volume is missing, or a `pg_dump`/`tar`
fails, `MANIFEST.txt` ends in `STATUS: INCOMPLETE`, the script exits **1**, and
**old backups are not pruned**. Retention counts only complete backups. Without
this, a stack left stopped would rotate every good backup away while cron
reported success. Retention and `restore.sh` share one rule
(`backup_is_complete` in `scripts/lib.sh`): a backup is complete only if its
last `STATUS:` line is `STATUS: COMPLETE`. A folder with no `STATUS:` line (a
backup killed mid-run, or one from before the marker existed) is incomplete for
both, and is pruned only once `BACKUP_RETENTION` complete backups are newer than
it. If you deliberately run only part of the stack, use
`./backup.sh --allow-partial` to accept missing components (real dump/tar errors
still fail).

Only **one backup runs at a time** per checkout (cron, a manual run, `update.sh`):
a second one exits **3** without touching anything. Two at once would share a
timestamped folder, and retention would count the other run's half-written
folder as a good backup and prune a complete one in its place. The lock
(`backups/.backup.lock`, via `flock` from util-linux) is released when the
backup's processes exit, even after `kill -9`. Without `flock` backup.sh warns
and runs unlocked. If `update.sh` finds a backup running, it does **not** update
(exit 1): it would have no backup of its own and would recreate containers in
the middle of the other one. Re-run it afterwards, or pass `--no-backup`.

#### Scheduling

```bash
./scripts/backup-cron.sh install                         # 03:00 every day
./scripts/backup-cron.sh install --schedule "30 2 * * *" --consistent
./scripts/backup-cron.sh status                          # job + last run
./scripts/backup-cron.sh status --max-age 26             # for a monitor
./scripts/backup-cron.sh remove
```

`install` adds a marked block to the crontab of the **user running it** and
replaces it on re-runs; every other line of that crontab is kept as it was. It
refuses (and changes nothing) if `crontab -l` fails for any reason other than
"no crontab", if the markers were edited into an unpaired state, if `.env` is
missing, or if this user cannot run `docker info` (so install it as root or as a
member of the `docker` group). The schedule is in the host's **local time**;
backup folders are named in UTC. The job puts the directory of `docker` on
`PATH`, because cron's default `PATH` is only `/usr/bin:/bin`, and carries
`DOCKER_HOST` / `DOCKER_CONTEXT` if they are set when you run `install` (rootless
Docker), because cron does not inherit your shell's environment. Each checkout has
its own block, so two checkouts on one host do not touch each other's job. If you
move the checkout, run `install` again from the new path.

Each scheduled run appends backup.sh's output to `backups/backup.log` (mode
600) and records the result in `backups/.cron-last-run`. It prints nothing when
the backup is complete and one line on stderr when it is not, so with a working
`MAILTO` cron mails you only failures. `status` exits **0** when the job is
installed and the last run was complete (or there has been none yet), and **1**
when the job is missing, the last run failed or was skipped (another backup held
the lock), or, with `--max-age HOURS`, when there is no complete scheduled
backup newer than that. That last check is what catches a cron daemon that is
not running at all; `status` also warns if it sees no `cron`/`crond` process.

### Restoring

`./scripts/restore.sh backups/<timestamp>` **overwrites** current data. Before
asking for confirmation it checks, without touching anything, that
`MANIFEST.txt` says `STATUS: COMPLETE` (otherwise it refuses unless you pass
`--allow-incomplete`) and that every dump and tarball is readable.

Only **one restore runs at a time**, and never alongside a backup of the same
checkout: both take `backups/.backup.lock` (via `flock` from util-linux), so a
restore that finds it held exits **3** without touching anything (a backup would
dump half-restored databases, or its retention could delete the folder being
restored from). The restore holds the lock from before it reads the backup until
it exits, including while it waits for you to type `yes`, so a scheduled backup
that fires meanwhile is skipped. That wait is bounded: with no answer within
`RESTORE_CONFIRM_TIMEOUT` seconds (default **600**, 1–86400) the restore aborts
with exit 1, untouched, so a forgotten prompt cannot block backups for days. The
lock is released when the restore and the `docker` commands it started exit,
even after `kill -9`. Without `flock` the restore warns and runs unlocked.

It also compares the **encryption keys** in `.env` with the backup's
`env.backup` (values are compared, never printed). n8n, Cal.com, Plausible
(2FA) and Open WebUI encrypt part of their data with a key from `.env`; restored
with a different key that data is unreadable, and n8n does not even start. So if
`N8N_ENCRYPTION_KEY`, `CALCOM_ENCRYPTION_KEY`, `PLAUSIBLE_TOTP_VAULT_KEY` or
`OPENWEBUI_SECRET_KEY` differs for a service being restored (typical after
re-running `generate-secrets.sh` on a new server), it refuses without touching
anything. Copy those lines from `env.backup` into `.env`, re-run the restore,
then run `./start.sh` so the containers pick up the key. `--ignore-key-mismatch`
restores anyway. Session-only keys (`CALCOM_NEXTAUTH_SECRET`,
`PLAUSIBLE_SECRET_KEY_BASE`, `PENPOT_SECRET_KEY`) only log people out, so they
just produce a warning.

- **Databases** (must be running): each dump is loaded into a temporary
  database with `ON_ERROR_STOP` in a single transaction, given the live
  database's own **database-level** grants (`GRANT ... ON DATABASE`), settings
  (`ALTER DATABASE ... SET`, `ALTER ROLE ... IN DATABASE ... SET`), owner,
  connection limit and comment (a `pg_dump` without `--create` does not carry
  them; table/schema grants come from the dump itself), then swapped in by
  renaming. Because they are copied from the **live** database, a restore does
  **not** undo a database-level permission change made after the backup (an
  unwanted `GRANT CONNECT`, an `ALTER ROLE ... IN DATABASE ... SET`): revert
  those by hand. Re-applied grants get the database owner as grantor. If anything fails the live database is left as it was. The previous
  database is kept as `<db>__pre_restore_<timestamp>` so a restore can be
  undone; it takes as much disk as the live database. Only the newest
  `RESTORE_KEEP_PREVIOUS` copies per database are kept (default **2**, integer
  1–9999, from the environment or `.env`): older ones are dropped after that
  database is restored, and listed by name **before** the confirmation. Two, not one, so that a second attempt (say, after
  restoring the wrong backup) does not drop the only copy of the original data
  (with `1` the script warns about exactly that).
  A copy someone is connected to is not forced; only exact
  `<db>__pre_restore_<14 digits>` names are pruned.
- **Interrupted** (Ctrl-C, SSH drop, `kill`, a closed output pipe, unexpected
  error): an exit trap first waits (up to 30 s) for statements of the restore
  that outlive their killed `docker exec` client (they keep running inside the
  container), then makes any database it had locked for the swap accept
  connections again, **checks** that it does, says whether the swap had already
  happened (`<db>` holds the restored data and the previous data is in the copy)
  or not, drops the temporary database and says the restore is NOT complete. If
  the check fails, or a statement is still running after 30 s, it prints the
  exact `psql` command to run. A volume: interrupted while its containers were
  being stopped or restarted, they are started again; while its contents were
  being replaced, they stay **stopped** (contents may be partial) and the
  `docker start` command is printed. `kill -9` (SIGKILL) cannot be trapped: after
  it, check `SELECT datname FROM pg_database WHERE NOT datallowconn` in each
  database container (only `template0` should be listed).
- **Volumes**: running containers that use the volume are stopped, the tarball
  is extracted into a staging directory on the same volume, and only then
  replaces the old contents (this needs free space for a second copy). If the
  extraction fails the old data is untouched and the containers are restarted;
  if it fails midway through the swap they are left **stopped** on purpose.
  Containers that were already stopped are not started.

It exits **0 only if everything in the backup was restored**; otherwise it lists
what was not restored and exits 1.

Schedule backups with `./scripts/backup-cron.sh install` (see
[Scheduling](#scheduling)).

### Off-host copies (encrypted)

A backup on the same disk as the stack dies with that disk, and it holds
`env.backup` with **every** key of the platform in clear. To keep a copy
elsewhere, seal it first: `./scripts/backup-seal.sh` turns a backup folder into
one encrypted file you can copy anywhere.

```bash
./scripts/backup-seal.sh keygen                    # once: secrets/backup-passphrase (0600)
./scripts/backup-seal.sh seal --latest             # -> backups/<timestamp>.tar.gz.gpg
./scripts/backup-seal.sh verify backups/<timestamp>.tar.gz.gpg
# on the new host, after copying the file and the passphrase back:
./scripts/backup-seal.sh unseal <timestamp>.tar.gz.gpg   # -> backups/<timestamp>/
./scripts/restore.sh backups/<timestamp>
```

- **Encryption:** GnuPG symmetric (AES-256, SHA-512 iterated-and-salted key
  derivation, integrity check), so a sealed file opens with plain
  `gpg -d FILE | tar -xz` on any host, even without this repository. Needs `gpg`
  (`apt install gnupg`). It runs in a throwaway GnuPG home: your keyring and
  agent are not touched, and the passphrase never appears on a command line.
- **Passphrase:** the first line of `BACKUP_PASSPHRASE_FILE` (environment or
  `.env`; default `secrets/backup-passphrase`, git-ignored). `keygen` never
  overwrites it. **Keep a copy of it off this host** (your own password
  manager): Vaultwarden is inside the backup, so it cannot be the only place.
  Lose the passphrase and the sealed copies are unreadable.
- **Checked both ways:** `seal` refuses an incomplete backup (unless
  `--allow-incomplete`), writes to a temporary name, then decrypts the result
  again (streamed: no plaintext is written next to the output, which may be the
  off-host disk) and compares its file list with the folder before renaming it;
  it prints the file's sha256 to compare after the copy. `unseal` decrypts into
  a temporary folder and refuses links, absolute paths, `..`, more than one
  top-level folder or a missing `MANIFEST.txt` before anything reaches
  `backups/`, and clears any setuid/setgid bit; it never overwrites a folder. A
  wrong passphrase, a truncated or a tampered file exits 1 and writes nothing.
  `verify` decrypts into a temporary folder under `TMPDIR`, so it needs free
  space there for the whole backup.
- **Not pruned:** `backup.sh` retention only counts folders, so sealed files in
  `backups/` stay until you move or delete them. Copying them off-host
  (`rsync`, `rclone`, a USB disk) is up to you; with cron, for example:
  `./backup.sh && ./scripts/backup-seal.sh seal --latest && rclone move backups/ remote:donalabs --include '*.gpg'`.

---

## Continuous Integration (CI)

GitHub Actions (in `.github/workflows/`) keep the repository stable. Every check
is **validation-only** — they never start a service, pull an
image, or need secrets — so they're fast and safe to run on every change.

Every pull request runs **one entry workflow, `ci.yml`**, with no path filter.
Its first job routes the changed files to the areas below, the affected areas
run, and a final always-on job, **`CI OK`**, aggregates the result.

| Job | File | What it checks | Runs when the PR touches |
|---|---|---|---|
| **route changes** | `ci.yml` + `.github/ci/changed-areas.sh` | tests + ShellCheck for the CI scripts themselves (`tests/ci.test.sh`), then decides which areas run | always |
| **Design System** | `design-system.yml` (reusable) | `pnpm install --frozen-lockfile`, then `pnpm typecheck`, `pnpm lint`, `pnpm build` for the monorepo | `design-system/**` |
| **Infrastructure** | `infra.yml` (reusable) | `docker compose config` for the root + every service + the proxy; every helper script is executable; ShellCheck on all scripts; script tests (`tests/run.sh`) | `services/**`, `proxy/**`, `scripts/**`, `tests/**`, `docker-compose.yml`, a root `*.sh`, or `.env.example` |
| **CI OK** | `ci.yml` + `.github/ci/gate.sh` | fails unless routing succeeded, every selected area passed and every other area was skipped | always |

**Make `CI OK` the only required status check** (Settings → Branches → branch
protection for `main` → *Require status checks* → `CI OK`). Don't require the
area jobs: they are skipped when unaffected, and a docs-only PR must still be
mergeable. `CI OK` fails if a selected area failed or was cancelled, or if the
routing itself broke.

Changing `ci.yml` or anything in `.github/ci/` runs **every** area. If the diff
range can't be computed (manual run, first push of a branch, force-push), every
area runs too: skipping is only ever a positive decision. Files outside every
area (README, `docs/`, a brand-new top-level folder) run nothing; the run
summary lists them so a new folder that needs validation is noticed and routed
in `changed-areas.sh`. Superseded PR runs are cancelled; `main` and merge-queue
runs never are (each gets its own concurrency group, so no commit on `main` goes
unvalidated). Changing a PR's base branch (or its title/body) re-runs CI, so a
green `CI OK` never refers to an old base.

**How infra validation stays hermetic:** `docker compose config` is a
client-side parse — it validates and interpolates the compose files (including
the root `include:` and the external `donalabs_edge` network) **without a
running Docker daemon and without pulling images**. The job generates a throwaway
`.env` with `./scripts/generate-secrets.sh` purely so interpolation has values.

**Run the same checks locally before pushing:**

```bash
# Design system (from design-system/)
pnpm install --frozen-lockfile && pnpm typecheck && pnpm lint && pnpm build

# Infrastructure (from repo root)
./scripts/generate-secrets.sh                       # create .env for interpolation
docker compose config -q                            # root (include of all services)
for f in services/*/docker-compose.yml; do (cd "$(dirname "$f")" && docker compose --env-file "$OLDPWD/.env" config -q); done
docker compose -f proxy/docker-compose.yml --env-file .env config -q
shellcheck --severity=warning --external-sources start.sh stop.sh update.sh backup.sh scripts/*.sh services/ytdlp/ytdlp.sh services/plausible/start-plausible.sh tests/*.sh tests/fakes/docker tests/fakes/crontab
./tests/run.sh                                      # script tests (fake docker, no daemon)

# CI routing + gate (from repo root)
bash tests/ci.test.sh
```

ShellCheck gates on **warning** and **error** severity; `info`/`style` notes are
advisory and don't fail CI. Library variables in `scripts/lib.sh` that are only
consumed by scripts which `source` it carry an inline `# shellcheck disable=SC2034`
so the linter can run clean at warning level.

Action versions are pinned to current majors (`actions/checkout@v7`,
`actions/setup-node@v6`, `pnpm/action-setup@v6`) which run on the Node 24 runtime;
pnpm is pinned to `10.33.0` to match the committed lockfile. See
[`design-system/docs/maintenance.md`](design-system/docs/maintenance.md#continuous-integration)
for the design-system CI details and how to bump these.

---

## Consuming these services from other projects

Attach your project's containers to the shared network and reach services by name:

```yaml
# In another project's docker-compose.yml
services:
  my-app:
    # ...
    networks: [donalabs_edge]
networks:
  donalabs_edge:
    external: true
```

Then, for example, `http://vaultwarden:80`, `http://n8n:5678`,
`http://open-webui:8080/api`. Full patterns and examples (APIs, webhooks,
tracking snippets, secrets): [`docs/consuming.md`](docs/consuming.md).

---

## Security

Highlights (full checklist in [`docs/security.md`](docs/security.md)):

- Secrets live only in `.env` (git-ignored, `chmod 600`) and are generated locally.
- Ports bind to `127.0.0.1` by default; public exposure goes through Caddy with TLS.
- Lock down first-run signups after creating your account in each service
  (`./scripts/signups.sh lock`).
- **Store all the services' admin credentials and API keys in Vaultwarden** — it
  is the central secrets manager for the platform.
- Keep encryption keys (`N8N_ENCRYPTION_KEY`, `CALCOM_ENCRYPTION_KEY`,
  `OPENWEBUI_SECRET_KEY`, Vaultwarden's `/data/rsa_key.pem`) stable and backed up.

---

## Next steps

1. Run `./scripts/preflight.sh` until it passes, then
   `./scripts/generate-secrets.sh` and `./start.sh`.
2. Create your account in each service, then close signups:
   `./scripts/signups.sh lock` (and `./scripts/signups.sh status` to check).
3. Save every service's admin credentials into **Vaultwarden**.
4. Point a model provider at **Open WebUI** (Ollama or an OpenAI-compatible API).
   `./scripts/health.sh` then checks, from inside the container, that it answers
   (a warning only: it never changes the exit status).
5. For public access, set real domains, `CADDY_BIND_ADDR=0.0.0.0` (and optionally
   `CADDY_ACME_EMAIL`) in `.env`, point each service's public URL at
   `https://<its domain>`, switch n8n and Penpot to Secure session cookies
   (`N8N_PROTOCOL=https`, `N8N_SECURE_COOKIE=true`, no
   `disable-secure-session-cookies` in `PENPOT_FLAGS`), run
   `./scripts/proxy.sh check` until it passes, then `./scripts/proxy.sh up`.
6. Schedule backups: `./scripts/backup-cron.sh install`, then check
   `./scripts/backup-cron.sh status` the next day.
