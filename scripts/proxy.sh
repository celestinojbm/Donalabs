#!/usr/bin/env bash
# =============================================================================
# DonaLabs — control the optional Caddy reverse proxy.
#
#   ./scripts/proxy.sh check      check the CADDY_* settings in .env (no Docker)
#   ./scripts/proxy.sh up         check, then start Caddy (single HTTPS entrypoint)
#   ./scripts/proxy.sh up --force start Caddy even if the check finds problems
#   ./scripts/proxy.sh down       stop and remove Caddy
#   ./scripts/proxy.sh validate   check the Caddyfile with the .env domains
#   ./scripts/proxy.sh logs       follow Caddy logs
#
# `check` (also run by `up`) refuses what would leave a public deployment
# broken: a domain that is not a bare hostname (scheme, port, path, spaces,
# wildcard), the same domain for two services, a malformed CADDY_ACME_EMAIL, and,
# for each service on a public domain, a public-URL setting (VW_DOMAIN,
# CALCOM_WEBAPP_URL, PLAUSIBLE_BASE_URL, PENPOT_PUBLIC_URI, N8N_WEBHOOK_URL,
# N8N_HOSTNAME) that does not point at https://<that domain>, and session
# cookies or URLs still set up for plain HTTP: for a public n8n,
# N8N_PROTOCOL other than https or N8N_SECURE_COOKIE other than true; for a
# public Penpot, `disable-secure-session-cookies` in PENPOT_FLAGS (it also warns
# about `disable-email-verification`); and, for a public Vaultwarden, a
# VW_ADMIN_TOKEN that does not protect /admin: a `$` Compose would expand (an
# Argon2 hash outside single quotes) or a short plain-text token. Domains under
# .localhost and 127.x addresses are local (this host only): Caddy uses its
# internal CA for them and their URLs are not checked; any other name or IP is
# reachable from the network. It also refuses a CADDY_BIND_ADDR (the interface
# Caddy's ports 80/443 bind to) that does not match: loopback while a domain is
# public (nobody could reach it, no certificate), or a network-facing bind while
# every domain is local (it would publish them: any client can ask for
# vault.localhost by Host/SNI). It warns when CADDY_IMAGE_TAG is a moving tag
# (2-alpine, latest) instead of an exact version. Settings are read like Docker
# Compose reads them: shell environment first, then .env, then the compose default.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

PROXY_COMPOSE="${DONALABS_ROOT}/proxy/docker-compose.yml"

# Service domain settings and their compose defaults (proxy/docker-compose.yml).
PROXY_DOMAINS=(
  "CADDY_VAULTWARDEN_DOMAIN vault.localhost"
  "CADDY_CALCOM_DOMAIN cal.localhost"
  "CADDY_PLAUSIBLE_DOMAIN analytics.localhost"
  "CADDY_PENPOT_DOMAIN design.localhost"
  "CADDY_N8N_DOMAIN n8n.localhost"
  "CADDY_OPENWEBUI_DOMAIN ai.localhost"
)

# Caddy version when CADDY_IMAGE_TAG is unset: the default of
# proxy/docker-compose.yml (tests/image-tags.test.sh keeps them equal).
CADDY_DEFAULT_TAG="2.11.9-alpine"

# setting KEY [DEFAULT]: the value Compose would use. A variable set in the shell
# (even empty) wins over .env; an empty result falls back to DEFAULT, as `:-`.
setting() {
  local key="$1" def="${2:-}" val=""
  if [ -n "${!key+x}" ]; then
    val="${!key}"
  else
    val="$(env_get "$ENV_FILE" "$key" 2>/dev/null)" || val=""
  fi
  printf '%s' "${val:-$def}"
}

# A bare DNS hostname: labels of letters, digits and inner hyphens, dot-separated.
is_hostname() {
  local h="$1" label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
  [ "${#h}" -le 253 ] && [[ "$h" =~ ^${label}(\.${label})*$ ]]
}

# Local: resolves to this host only, so no public certificate (Caddy serves it
# from its internal CA) and no public URL. A LAN or public IP is NOT local: it is
# reached from other machines, so its services need https://<IP> URLs too.
is_local_host() {
  local h="${1,,}"
  [ "$h" = localhost ] && return 0
  [[ "$h" == *.localhost ]] && return 0
  [[ "$h" =~ ^127(\.[0-9]+){3}$ ]] && return 0
  return 1
}

# is_exact_tag TAG: names one release (2.11.9, 2.11.9-alpine) or a digest, not a
# tag upstream moves (latest, alpine, 2, 2-alpine, 2.11-alpine).
is_exact_tag() {
  [[ "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9_.-]+)?$ || "$1" =~ @sha256:[0-9a-f]{64}$ ]]
}

PROXY_ERRORS=0
proxy_problem() { PROXY_ERRORS=$((PROXY_ERRORS + 1)); err "$*"; }

# PENPOT_FLAGS default in services/penpot/docker-compose.yml (`:-`), so an unset
# or empty value is checked as what the containers would actually get.
PENPOT_DEFAULT_FLAGS="enable-registration enable-login-with-password disable-email-verification disable-secure-session-cookies enable-prepl-server enable-mcp"

# has_flag FLAG LIST: FLAG is one of the words of LIST, separated by whitespace
# or commas, as Penpot's backend splits PENPOT_FLAGS (`[\s,]+`).
# `read -ra` splits without globbing, so a `*` in the value stays literal.
has_flag() {
  local w words=()
  IFS=$' \t\n,' read -ra words <<<"$2" || true
  for w in "${words[@]+"${words[@]}"}"; do [ "$w" = "$1" ] && return 0; done
  return 1
}

# Shortest plain-text VW_ADMIN_TOKEN accepted on a public domain: random tokens
# are longer (16 bytes are 22+ characters in base64, 32 in hex), passwords rarely.
VW_ADMIN_TOKEN_MIN=20

# container_value KEY: sets CONTAINER_VAL to what the container gets for KEY once
# Compose has expanded .env; returns 1 if a `$` would be expanded. Compose keeps
# `$` literal inside 'single quotes' (where `$$` stays `$$`), and elsewhere as
# `$$` or, in "double quotes", as `\$`; a value from the shell environment is
# never expanded. Any other `$` counts, even one Compose might leave alone:
# single quotes are right for all of them.
container_value() {
  local key="$1" line raw val="" literal=1 bs=$'\001' dollar=$'\002'
  if [ -n "${!key+x}" ]; then CONTAINER_VAL="${!key}"; return 0; fi
  while IFS= read -r line || [ -n "$line" ]; do
    env_parse_line "$line" || continue
    [ "$ENV_LINE_KEY" = "$key" ] || continue
    raw="${line#*[=:]}"; raw="${raw#"${raw%%[![:space:]]*}"}"
    literal=0
    case "$raw" in
      \'*) literal=1 ;;
      \"*) # Set escapes aside, `\\` first: in `\\$` the `$` is not escaped.
           raw="${raw//\\\\/$bs}"; raw="${raw//\\\$/$dollar}"
           env_parse_line "$key=$raw" ;;
    esac
    val="$ENV_LINE_VAL"
  done < "$ENV_FILE"
  if [ "$literal" -eq 0 ]; then
    val="${val//\$\$/$dollar}"
    [[ "$val" != *\$* ]] || return 1
    val="${val//$dollar/\$}"; val="${val//$bs/\\}"
  fi
  CONTAINER_VAL="$val"
}

# check_vw_admin_token DOMAIN: /admin of a public Vaultwarden (it can read the
# config, invite and delete users) must not hang on a guessable token. Never
# prints the token. Empty is fine: Vaultwarden then disables /admin.
check_vw_admin_token() {
  local token CONTAINER_VAL=""
  if ! container_value VW_ADMIN_TOKEN; then
    proxy_problem "VW_ADMIN_TOKEN has a \$ outside single quotes: Compose expands it, so an Argon2 hash reaches Vaultwarden as a short, guessable plain-text token. Write VW_ADMIN_TOKEN='...' in .env, then ./start.sh vaultwarden"
    return 0
  fi
  token="${CONTAINER_VAL//[[:space:]]/}"
  case "$CONTAINER_VAL" in
    \$argon2*) return 0 ;;
  esac
  [ -n "$token" ] || return 0
  if [ "${#token}" -lt "$VW_ADMIN_TOKEN_MIN" ]; then
    proxy_problem "VW_ADMIN_TOKEN is a plain-text token shorter than $VW_ADMIN_TOKEN_MIN characters but https://$1/admin is public: use an Argon2 hash (services/vaultwarden/README.md) or a long random token, or leave it empty to disable /admin"
  else
    warn "VW_ADMIN_TOKEN is in plain text: on a public domain prefer an Argon2 hash, which must reach Vaultwarden starting with a single \$ (services/vaultwarden/README.md)"
  fi
}

# url_points_at KEY DEFAULT DOMAIN [SUFFIX]: KEY must be https://DOMAIN[SUFFIX]
# (a trailing slash is tolerated unless SUFFIX gives one).
url_points_at() {
  local key="$1" def="$2" domain="$3" suffix="${4:-}" val got want
  val="$(setting "$key" "$def")"
  want="https://${domain}${suffix}"
  got="$val"
  [ -n "$suffix" ] || got="${got%/}"
  if [ "${got,,}" != "${want,,}" ]; then
    proxy_problem "$key is '$val' but its domain is public: set $key=$want"
  fi
}

proxy_check() {
  PROXY_ERRORS=0
  local entry key def val seen="" public=0 email bind caddy_bind local_names=""
  local -A domain_of=()
  for entry in "${PROXY_DOMAINS[@]}"; do
    key="${entry%% *}"; def="${entry#* }"
    val="$(setting "$key" "$def")"
    domain_of[$key]="$val"
    if ! is_hostname "$val"; then
      proxy_problem "$key='$val' is not a bare hostname (no scheme, port, path, spaces or wildcard)"
      continue
    fi
    if [[ " $seen " == *" ${val,,} "* ]]; then
      proxy_problem "$key='$val' is already used by another service (each needs its own hostname)"
    fi
    seen="$seen ${val,,}"
    if is_local_host "$val"; then
      local_names="$local_names $val"
    else
      public=1
    fi
  done

  email="$(setting CADDY_ACME_EMAIL)"
  if [ -n "$email" ]; then
    if ! [[ "$email" =~ ^[^@[:space:]]+@([^@[:space:]]+\.[^@[:space:].]+)$ ]]; then
      proxy_problem "CADDY_ACME_EMAIL='$email' is not an email address"
    else
      case "${BASH_REMATCH[1],,}" in
        example.com|example.org|example.net|localhost|*.localhost|*.example.com|*.example.org|*.example.net)
          proxy_problem "CADDY_ACME_EMAIL uses '${BASH_REMATCH[1]}', which certificate authorities reject: use a real address or leave it empty" ;;
      esac
    fi
  elif [ "$public" = 1 ]; then
    warn "CADDY_ACME_EMAIL is empty: certificates still work, but the CA has no contact for this account"
  fi

  # `up` does not pull a tag this host already has, so a moving one stays at
  # whatever version it meant on the day it was first pulled.
  val="$(setting CADDY_IMAGE_TAG "$CADDY_DEFAULT_TAG")"
  if ! is_exact_tag "$val"; then
    warn "CADDY_IMAGE_TAG='$val' is a moving tag: Docker keeps the copy it first pulled, so Caddy may be an old release without security fixes. Set an exact version in .env (this repo ships CADDY_IMAGE_TAG=$CADDY_DEFAULT_TAG)"
  fi

  # Public URLs the services build links, cookies and webhooks from.
  local d
  d="${domain_of[CADDY_VAULTWARDEN_DOMAIN]}"
  if is_hostname "$d" && ! is_local_host "$d"; then
    url_points_at VW_DOMAIN "http://localhost:8200" "$d"
    check_vw_admin_token "$d"
  fi
  d="${domain_of[CADDY_CALCOM_DOMAIN]}"
  if is_hostname "$d" && ! is_local_host "$d"; then
    url_points_at CALCOM_WEBAPP_URL "http://localhost:3000" "$d"
    warn "Cal.com on $d also needs an image rebuilt with NEXT_PUBLIC_WEBAPP_URL=https://$d (services/calcom/README.md)"
  fi
  d="${domain_of[CADDY_PLAUSIBLE_DOMAIN]}"
  if is_hostname "$d" && ! is_local_host "$d"; then
    url_points_at PLAUSIBLE_BASE_URL "http://localhost:8210" "$d"
  fi
  d="${domain_of[CADDY_PENPOT_DOMAIN]}"
  if is_hostname "$d" && ! is_local_host "$d"; then
    url_points_at PENPOT_PUBLIC_URI "http://localhost:9001" "$d"
    # Penpot marks its session cookie Secure unless this flag says otherwise:
    # with it, the login cookie would also travel over plain http.
    val="$(setting PENPOT_FLAGS "$PENPOT_DEFAULT_FLAGS")"
    if has_flag disable-secure-session-cookies "$val"; then
      proxy_problem "PENPOT_FLAGS has disable-secure-session-cookies but its domain is public: remove it (the session cookie must be Secure over HTTPS)"
    fi
    if has_flag disable-email-verification "$val"; then
      warn "PENPOT_FLAGS has disable-email-verification: on $d anyone who can register uses any address unchecked; remove it once PENPOT_SMTP_* sends mail (services/penpot/README.md)"
    fi
  fi
  d="${domain_of[CADDY_N8N_DOMAIN]}"
  if is_hostname "$d" && ! is_local_host "$d"; then
    url_points_at N8N_WEBHOOK_URL "http://localhost:5678/" "$d" "/"
    val="$(setting N8N_HOSTNAME localhost)"
    [ "${val,,}" = "${d,,}" ] || proxy_problem "N8N_HOSTNAME is '$val' but its domain is public: set N8N_HOSTNAME=$d"
    # n8n builds its editor and OAuth callback URLs from N8N_PROTOCOL, and only
    # marks the auth cookie Secure with N8N_SECURE_COOKIE=true (exact values).
    val="$(setting N8N_PROTOCOL http)"
    [ "$val" = https ] || proxy_problem "N8N_PROTOCOL is '$val' but its domain is public: set N8N_PROTOCOL=https"
    val="$(setting N8N_SECURE_COOKIE false)"
    [ "$val" = true ] || proxy_problem "N8N_SECURE_COOKIE is '$val' but its domain is public: set N8N_SECURE_COOKIE=true (the auth cookie must be Secure over HTTPS)"
  fi

  # Where Caddy listens must match the domains (see the header).
  caddy_bind="$(setting CADDY_BIND_ADDR 127.0.0.1)"
  if ! [[ "$caddy_bind" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    proxy_problem "CADDY_BIND_ADDR='$caddy_bind' is not an IPv4 address (127.0.0.1 = this host only, 0.0.0.0 = public)"
  elif [[ "$caddy_bind" == 127.* ]]; then
    [ "$public" = 0 ] || proxy_problem "CADDY_BIND_ADDR=$caddy_bind: Caddy would listen on this host only, so the public domains are unreachable and get no certificate: set CADDY_BIND_ADDR=0.0.0.0"
  elif [ "$public" = 0 ]; then
    proxy_problem "CADDY_BIND_ADDR=$caddy_bind publishes Caddy to the network although every domain is local: anyone who reaches this host can open${local_names} by sending that name. Set CADDY_BIND_ADDR=127.0.0.1, or give the services real domains"
  elif [ -n "$local_names" ]; then
    warn "CADDY_BIND_ADDR=$caddy_bind: the local domains${local_names} are reachable from the network too (any client can send that Host/SNI); a .localhost name does not keep a service private"
  fi

  if [ "$public" = 1 ]; then
    bind="$(setting BIND_ADDR 127.0.0.1)"
    case "$bind" in
      127.*|::1|localhost) ;;
      *) warn "BIND_ADDR=$bind also publishes every service over plain HTTP, around Caddy; use 127.0.0.1 for a public deployment" ;;
    esac
  fi

  if [ "$PROXY_ERRORS" -gt 0 ]; then
    err "proxy check: $PROXY_ERRORS problem(s) in .env"
    return 1
  fi
  if [ "$public" = 1 ]; then
    ok "proxy check passed (public domains: point their DNS at this host and open ports 80/443)"
  else
    ok "proxy check passed (local *.localhost domains, internal CA, Caddy on $caddy_bind only)"
  fi
}

# Export the values the compose file passes to Caddy (so `validate` checks what
# `up` would serve) and set CADDY_ENV_ARGS to one `-e NAME` per variable: given
# only a name, `docker run` takes the value from its environment, so the values
# (the ACME email included) never show up in the process list (ps).
caddy_env_export() {
  local entry key def val email
  CADDY_ENV_ARGS=()
  for entry in "${PROXY_DOMAINS[@]}"; do
    key="${entry%% *}"; def="${entry#* }"
    val="$(setting "$key" "$def")"
    export "$key=$val"
    CADDY_ENV_ARGS+=(-e "$key")
  done
  email="$(setting CADDY_ACME_EMAIL)"
  export CADDY_ACME_EMAIL="$email" CADDY_ACME_EMAIL_DIRECTIVE="${email:+email $email}"
  CADDY_ENV_ARGS+=(-e CADDY_ACME_EMAIL -e CADDY_ACME_EMAIL_DIRECTIVE)
}

require_env

case "${1:-}" in
  check)
    proxy_check
    ;;
  up)
    if [ "${2:-}" = --force ]; then
      proxy_check || warn "starting Caddy anyway (--force)"
    elif ! proxy_check; then
      err "Caddy not started. Fix .env, or run ./scripts/proxy.sh up --force"
      exit 1
    fi
    require_docker
    ensure_network
    docker compose -f "$PROXY_COMPOSE" --env-file "$ENV_FILE" up -d
    ok "Caddy started. Configured hostnames come from CADDY_* in .env."
    ;;
  down)
    require_docker
    docker compose -f "$PROXY_COMPOSE" --env-file "$ENV_FILE" down
    ok "Caddy stopped."
    ;;
  validate)
    require_docker
    tag="$(setting CADDY_IMAGE_TAG "$CADDY_DEFAULT_TAG")"
    caddy_env_export
    docker run --rm "${CADDY_ENV_ARGS[@]}" \
      -v "${DONALABS_ROOT}/proxy/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" \
      "caddy:${tag}" \
      caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
    ;;
  logs)
    require_docker
    docker compose -f "$PROXY_COMPOSE" --env-file "$ENV_FILE" logs -f
    ;;
  *)
    echo "usage: ./scripts/proxy.sh {check|up [--force]|down|validate|logs}"; exit 1 ;;
esac
