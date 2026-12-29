# DonaLabs — Security considerations

A practical checklist for running DonaLabs safely. None of this is exotic — it is
the set of defaults and habits that keep a self-hosted platform out of trouble.

## Secrets

- **Generated locally, never committed.** `scripts/generate-secrets.sh` creates
  `.env` with strong random secrets and `chmod 600`s it. `.env`, `backups/`, and
  runtime data are git-ignored — only `.env.example` (placeholders) is tracked.
- **The generator fails closed and never half-writes `.env`.** It writes to a
  0600 temp file and renames it over `.env`, so a crash or full disk cannot
  truncate existing keys. If any `GENERATE` would survive (a key with no
  generator, or a line like `KEY = GENERATE`), it exits with an error and leaves
  `.env` untouched. CRLF endings and `export KEY=` lines are understood.
- **Placeholders never start.** `./start.sh` and `./update.sh` refuse a `.env`
  that still holds a literal `GENERATE` (e.g. one copied by hand from
  `.env.example`), naming only the keys, so no database, admin panel or
  encryption key runs with the password "GENERATE". Run
  `./scripts/generate-secrets.sh` to fill them.
- **Quote an Argon2 `VW_ADMIN_TOKEN` with single quotes.** Otherwise Compose
  expands each `$` and Vaultwarden's `/admin` is left with a guessable plain-text
  token. For a public vault, `./scripts/proxy.sh check` refuses that and any
  plain-text token under 20 characters, and warns about a longer plain-text one.
- **Vaultwarden is the source of truth for credentials.** After first-run, store
  every service's admin login and API keys in Vaultwarden. Don't scatter secrets
  across notes and shell history.
- **Encryption keys are irreplaceable — back them up.** If these are lost, the
  corresponding data becomes unreadable:
  - `N8N_ENCRYPTION_KEY` — decrypts stored n8n credentials.
  - `CALCOM_ENCRYPTION_KEY` — decrypts stored calendar/OAuth tokens (never change
    it after first use).
  - `OPENWEBUI_SECRET_KEY` — sessions and encrypted data (if it changes, everyone
    is logged out).
  - Vaultwarden's `/data/rsa_key.pem` — JWT signing keys; losing it logs out all
    clients. It lives in the `donalabs_vaultwarden_data` volume and is captured by
    `./backup.sh`.

## Network exposure

- **Default is local-only.** Published ports bind to `127.0.0.1` (`BIND_ADDR`).
  Nothing is reachable from the LAN/Internet until you change that or add a proxy.
  With any other `BIND_ADDR` (in `.env` or the shell), `./start.sh` and
  `./update.sh` warn before starting anything: every service is then served over
  plain HTTP, and Docker's published ports usually bypass host firewalls such as
  `ufw`. It is only a warning, and a direct `docker compose up` does not show it.
  With one specific address (e.g. `192.168.1.20`) the ports answer only there, not
  on `localhost`: `./scripts/health.sh` probes that address, and the public URLs
  in `.env` (`VW_DOMAIN`, `PENPOT_PUBLIC_URI`...) must be changed to match.
  Cal.com is the exception: its published image only works at
  `http://localhost:3000`, so it needs a rebuilt image
  ([Cal.com README](../services/calcom/README.md)), even if its probe answers.
- **Databases are private.** They sit on per-service internal networks and never
  join `donalabs_edge`, so no other project (or attacker on the edge) can reach
  them directly.
  `./scripts/verify-stack.sh` checks it on the running stack: a manual
  `docker network connect` or another project joining a private network shows up.
- **Expose through Caddy, not by widening binds.** For public access, set real
  domains and `CADDY_BIND_ADDR=0.0.0.0` (Caddy itself listens on `127.0.0.1` by
  default), run `./scripts/proxy.sh check` (it refuses malformed or duplicate
  domains, public URLs still pointing at `localhost`, and a Caddy bind that does
  not match the domains, such as `0.0.0.0` with only `*.localhost` names, which
  would publish them to anyone sending that Host; and session cookies left for
  plain HTTP on a public service: `N8N_PROTOCOL` other than `https`,
  `N8N_SECURE_COOKIE` other than `true`, or `disable-secure-session-cookies` in
  `PENPOT_FLAGS`, whose unset default has it; it warns if `BIND_ADDR` would
  also expose the services over plain HTTP, and about Penpot's
  `disable-email-verification`), then
  `./scripts/proxy.sh up`, and open only 80/443 on the host. Caddy terminates
  TLS and forwards to the internal ports.
- **HTTPS is required for real Vaultwarden use** (its web vault needs a secure
  context). `http://localhost` counts as secure for local use; a public plain-HTTP
  deployment will not work — always front it with Caddy.

## Accounts & access

- **Lock down signups after first-run.** Each service defaults to allowing the
  first account so you can bootstrap. Then run `./scripts/signups.sh lock`: it
  sets the values below in `.env` and recreates the running containers that
  still have signups open. `./scripts/signups.sh status` checks both `.env` and
  the running containers, and exits 2 if anything is open (usable from cron).
  - `VW_SIGNUPS_ALLOWED=false` (Vaultwarden; saving anything in `/admin` writes
    `config.json`, which overrides `.env`: check "Allow new signups" there too)
  - `PLAUSIBLE_DISABLE_REGISTRATION=true` (Plausible)
  - `OPENWEBUI_ENABLE_SIGNUP=false` (Open WebUI; once its Admin Panel settings
    are saved, even for another field, the stored value overrides `.env`)
  - `disable-registration` in `PENPOT_FLAGS`, instead of `enable-registration`
    (Penpot registers by default: just removing `enable-registration` leaves it open)
  - Cal.com has no switch here: keep it on `127.0.0.1` or behind Caddy.
  - To add a user later: `./scripts/signups.sh unlock <service>`, then `lock`.
  - Penpot: for public use, remove `disable-email-verification` from `PENPOT_FLAGS`.
- **Protect admin surfaces.** Vaultwarden's `/admin` is gated by `VW_ADMIN_TOKEN`
  (upgradable to an Argon2 hash). Don't expose Cal.com's Prisma Studio publicly.
- **Restrict CORS.** Open WebUI ships with `CORS_ALLOW_ORIGIN=*`. Here it defaults to
  the local host port and the Caddy domain (`OPENWEBUI_CORS_ALLOW_ORIGIN`). Don't set it
  back to `*` for a public deployment.

## The yt-dlp wrapper

- **No unsafe execution.** `services/ytdlp/ytdlp.sh` never forwards arbitrary
  flags (which could enable yt-dlp `--exec`, i.e. command execution), runs with
  `--ignore-config` (so a planted config can't inject flags), only accepts
  `http(s)` URLs (rejecting `file://` and option-injection like `--exec=...`),
  passes URLs as `argv` after `--`, and runs as a non-root user in a throwaway
  container. Bump `YTDLP_VERSION` regularly — extractors and security fixes ship
  fast (use ≥ `2026.07.04`, which fixes CVE-2026-55404; the wrapper refuses to
  build or run anything older, and the image build refuses it too; an image
  already built from an older version still runs with a direct `docker run`).

## Updates & backups

- **Pin versions; update deliberately.** Application images, Caddy included, are
  pinned to an exact version in `.env`; the databases are pinned in the compose
  files to the release line each service supports (e.g. `postgres:16-alpine`).
  Review upstream release notes before a major bump, then
  `./update.sh <service>` (it takes a safety backup first).
- **Keep Caddy current: it faces the Internet.** Follow its security releases,
  bump `CADDY_IMAGE_TAG` and run `./scripts/proxy.sh up` (`update.sh` does not
  touch the proxy). An older `.env` may still say `2-alpine`, which stays at the
  release first pulled; `./scripts/proxy.sh check` warns about it.
- **Back up regularly and keep backups private.** `./backup.sh` includes a copy of
  `.env` (with all keys). Store backups somewhere encrypted/off-host; a backup is
  as sensitive as the live platform. Each `backups/<timestamp>/` folder is mode
  0700, so other users of the host cannot read it (`backup.sh` also closes older
  0755 ones); that mode does not follow a single file copied out of the folder.
  `./scripts/backup-seal.sh seal --latest`
  encrypts one into a single file for that (README, *Off-host copies*); keep its
  passphrase off the host too, since Vaultwarden is inside the backup.

## Host hygiene

- Keep Docker Engine and the host patched.
- Run the platform as an unprivileged operator where possible; the containers
  themselves drop to non-root users where the images support it.
- Monitor with `./scripts/health.sh` (or wire the endpoints into your uptime tool).
  The script also exits 1 when a container with no endpoint of its own is down
  (Penpot's exporter, MCP server or Valkey), which the endpoints alone do not show.
  It expects the whole stack: a service you stopped on purpose counts as down.
  It also warns when a disk Docker writes to, or the one holding `backups/`, has
  under 10 GB free, and exits 1 when a Docker one has under 2 GB: a full disk stops
  the databases while the endpoints may still answer.
