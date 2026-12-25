# DonaLabs — Caddy reverse proxy (optional)

A single HTTPS entrypoint for all DonaLabs services, with **automatic TLS**
(Let's Encrypt for real domains, an internal CA for `*.localhost`) and
transparent WebSocket support. It is opt-in: the core services run fine over
`http://localhost` without it.

## What it does

Caddy runs on the shared `donalabs_edge` network and routes each hostname to the
right service's **internal** port:

| Hostname (`.env`) | → | Service |
|---|---|---|
| `CADDY_VAULTWARDEN_DOMAIN` | → | `vaultwarden:80` |
| `CADDY_CALCOM_DOMAIN` | → | `calcom:3000` |
| `CADDY_PLAUSIBLE_DOMAIN` | → | `plausible:8000` |
| `CADDY_PENPOT_DOMAIN` | → | `penpot-frontend:8080` |
| `CADDY_N8N_DOMAIN` | → | `n8n:5678` |
| `CADDY_OPENWEBUI_DOMAIN` | → | `open-webui:8080` |

## Usage

```bash
./scripts/proxy.sh check      # check the CADDY_* settings in .env (no Docker needed)
./scripts/proxy.sh up         # check, then start Caddy (ports 80/443); --force skips the check
./scripts/proxy.sh down       # stop and remove Caddy
./scripts/proxy.sh validate   # check the Caddyfile with the .env domains and email
./scripts/proxy.sh logs       # follow logs
```

Prerequisites: the core services are running (`./start.sh`) and the
`donalabs_edge` network exists (created automatically).

## Local testing

The defaults use `*.localhost` hostnames. Caddy issues certificates from its own
internal CA, so you'll get a browser trust warning unless you install Caddy's root
(`docker exec donalabs-caddy cat /data/caddy/pki/authorities/local/root.crt`).
`http://localhost:<port>` direct access remains available regardless.

Caddy's ports 80/443 bind to `CADDY_BIND_ADDR`, `127.0.0.1` by default. Keep it
that way while the domains are `*.localhost`: a `.localhost` name resolves to
this host only, but any client that reaches ports 80/443 can still ask Caddy for
`vault.localhost` by name (`curl -k --resolve vault.localhost:443:<host IP> …`),
so a network-facing bind would publish every service. `check` refuses that.

## Production

1. Point DNS `A`/`AAAA` records for each hostname at this host.
2. In `.env`, set the `CADDY_*_DOMAIN` values to your real domains and
   `CADDY_BIND_ADDR=0.0.0.0` (IPv4; Caddy listens on this host only by default,
   and Let's Encrypt must reach ports 80/443). Optionally
   set `CADDY_ACME_EMAIL` (the ACME account contact; Let's Encrypt no longer
   sends expiry emails, so it is not a renewal reminder). The compose file turns
   it into the Caddyfile's global `email` line; nothing to uncomment.
3. Point each public service's URL at its domain, or links, logins and webhooks
   keep pointing at `localhost`:

   | Domain | Setting | Value |
   |---|---|---|
   | `CADDY_VAULTWARDEN_DOMAIN` | `VW_DOMAIN` | `https://<domain>` |
   | `CADDY_CALCOM_DOMAIN` | `CALCOM_WEBAPP_URL` | `https://<domain>` (plus the image rebuild below) |
   | `CADDY_PLAUSIBLE_DOMAIN` | `PLAUSIBLE_BASE_URL` | `https://<domain>` |
   | `CADDY_PENPOT_DOMAIN` | `PENPOT_PUBLIC_URI` | `https://<domain>` |
   | `CADDY_N8N_DOMAIN` | `N8N_WEBHOOK_URL` · `N8N_HOSTNAME` | `https://<domain>/` · `<domain>` |

4. `./scripts/proxy.sh check` — refuses (exit 1) a domain that is not a bare
   hostname (scheme, port, path, spaces, wildcard), one domain for two
   services, a malformed or reserved (`example.com`, `localhost`) email, any
   URL in the table that does not match its public domain, and a
   `CADDY_BIND_ADDR` that does not match the domains (loopback with a public
   domain; a network-facing bind when every domain is local). For a public
   Vaultwarden it also refuses a `VW_ADMIN_TOKEN` with a `$` outside single
   quotes (Compose would expand it, breaking an Argon2 hash) or a plain-text one
   under 20 characters, and warns about a longer plain-text one. It warns about an
   empty email, Cal.com's rebuild, a `BIND_ADDR` other than `127.0.0.1`
   (services would also be reachable over plain HTTP, around Caddy), and local
   domains left next to public ones (they are reachable from the network too:
   a `.localhost` name does not keep a service private). Domains under
   `.localhost` and `127.x` addresses are local and skip the URL check; a LAN or
   public IP is not local.
5. Open ports **80** and **443** on the host/firewall.
6. `./scripts/proxy.sh up` — runs the same check and starts nothing if it fails
   (`up --force` starts anyway). Caddy obtains and renews certificates
   automatically.

## Updating Caddy

`CADDY_IMAGE_TAG` in `.env` names an exact version. Review the
[release notes](https://github.com/caddyserver/caddy/releases), bump it, then:

```bash
./scripts/proxy.sh validate   # check the Caddyfile with the new version
./scripts/proxy.sh up         # pulls it and recreates the container
```

`./update.sh` does not touch the proxy. If your `.env` predates the exact version
and still says `CADDY_IMAGE_TAG=2-alpine`, change it: `up` does not pull a tag
the host already has, so that Caddy stays at the release it was first pulled at.
`check` warns about any moving tag.

### Cal.com note

Cal.com bakes its public URL into the image at build time. To serve it on a real
domain you must **rebuild** the Cal.com image with
`NEXT_PUBLIC_WEBAPP_URL=https://<your cal domain>` and set `CALCOM_WEBAPP_URL`
accordingly — see [`../services/calcom/README.md`](../services/calcom/README.md).
Routing alone is not enough for Cal.com.

## Data

Certificates and Caddy state persist in the `donalabs_caddy_data` and
`donalabs_caddy_config` volumes, so restarts don't re-issue certificates.
