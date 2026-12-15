#!/usr/bin/env bash
# Tests for scripts/proxy.sh and the proxy's CADDY_ACME_EMAIL wiring:
#   * `check` accepts the shipped defaults and a coherent public setup, and
#     refuses what would leave a public deployment broken (not a bare hostname,
#     a domain shared by two services, a bad or reserved email, public-URL
#     settings that do not point at https://<domain>); local domains
#     (*.localhost, IPs) never need matching URLs;
#   * settings are read like Compose: shell environment, then .env, then default;
#   * `up` runs the check first and never reaches Docker when it fails, unless
#     --force; `validate` passes Caddy the same domains and email as `up`;
#   * the compose file turns CADDY_ACME_EMAIL into the Caddyfile's `email`
#     directive, empty when unset (checked with the real `docker compose config`
#     when it is available, required in CI).
#
# Docker is a stub local to this test that records each call's argv (one
# argument per line).
#
#   bash tests/proxy.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "proxy.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
not() { ! "$@"; }
has() { grep -qF -- "$1" <<<"$OUT"; }
called() { grep -rqxF -- "$1" "$SB/calls" 2>/dev/null; }
n_calls() { find "$SB/calls" -type f | wc -l | tr -d ' '; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- sandbox -----------------------------------------------------------------
# A copy of the files proxy.sh relies on, with its own .env, so the real one is
# never read.
new_sandbox() {
  SB="$WORK/sb.$RANDOM$RANDOM"
  mkdir -p "$SB/scripts" "$SB/proxy/caddy" "$SB/bin" "$SB/calls"
  cp "$REPO/scripts/lib.sh" "$REPO/scripts/proxy.sh" "$SB/scripts/"
  cp "$REPO/proxy/docker-compose.yml" "$SB/proxy/"
  cp "$REPO/proxy/caddy/Caddyfile" "$SB/proxy/caddy/"
  chmod +x "$SB/scripts/proxy.sh"
  : > "$SB/.env"
  cat > "$SB/bin/docker" <<'SH'
#!/usr/bin/env bash
dir="${FAKE_CALLS:?}"
n=$(( $(find "$dir" -type f | wc -l) + 1 ))
printf '%s\n' "$@" > "$dir/$n"
exit 0
SH
  chmod +x "$SB/bin/docker"
}

# env_set KEY VALUE: append to the sandbox .env (last assignment wins).
env_set() { printf '%s=%s\n' "$1" "$2" >> "$SB/.env"; }

# A coherent public setup on donalabs.dev.
public_env() {
  local d=donalabs.dev
  env_set CADDY_VAULTWARDEN_DOMAIN "vault.$d"
  env_set CADDY_CALCOM_DOMAIN "cal.$d"
  env_set CADDY_PLAUSIBLE_DOMAIN "analytics.$d"
  env_set CADDY_PENPOT_DOMAIN "design.$d"
  env_set CADDY_N8N_DOMAIN "n8n.$d"
  env_set CADDY_OPENWEBUI_DOMAIN "ai.$d"
  env_set CADDY_ACME_EMAIL "ops@$d"
  env_set VW_DOMAIN "https://vault.$d"
  env_set CALCOM_WEBAPP_URL "https://cal.$d"
  env_set PLAUSIBLE_BASE_URL "https://analytics.$d"
  env_set PENPOT_PUBLIC_URI "https://design.$d"
  env_set N8N_WEBHOOK_URL "https://n8n.$d/"
  env_set N8N_HOSTNAME "n8n.$d"
}

# px <args...>: run proxy.sh with a clean environment for the settings it reads.
# Extra environment for one call goes in PX_ENV (an array of NAME=value).
PX_ENV=()
px() {
  set +e
  OUT="$(env -u CADDY_VAULTWARDEN_DOMAIN -u CADDY_CALCOM_DOMAIN -u CADDY_PLAUSIBLE_DOMAIN \
      -u CADDY_PENPOT_DOMAIN -u CADDY_N8N_DOMAIN -u CADDY_OPENWEBUI_DOMAIN -u CADDY_ACME_EMAIL \
      -u CADDY_IMAGE_TAG -u VW_DOMAIN -u CALCOM_WEBAPP_URL -u PLAUSIBLE_BASE_URL \
      -u PENPOT_PUBLIC_URI -u N8N_WEBHOOK_URL -u N8N_HOSTNAME -u BIND_ADDR -u EDGE_NETWORK \
      PATH="$SB/bin:$PATH" FAKE_CALLS="$SB/calls" "${PX_ENV[@]+"${PX_ENV[@]}"}" \
      "$SB/scripts/proxy.sh" "$@" 2>&1)"
  RC=$?
  set -e
  PX_ENV=()
}

# --- check: defaults and a coherent public setup -----------------------------
new_sandbox
px check
check "shipped defaults (*.localhost) pass the check" [ "$RC" -eq 0 ]
check "defaults are reported as local" has "local *.localhost domains"
check "check never calls docker" [ "$(n_calls)" -eq 0 ]

new_sandbox; cp "$REPO/.env.example" "$SB/.env"
px check
check ".env.example passes the check" [ "$RC" -eq 0 ]

new_sandbox; public_env
px check
check "a coherent public setup passes" [ "$RC" -eq 0 ]
check "public setup reminds about DNS and ports" has "open ports 80/443"
check "public Cal.com warns about the image rebuild" has "NEXT_PUBLIC_WEBAPP_URL=https://cal.donalabs.dev"
check "no email warning when the email is set" not has "CADDY_ACME_EMAIL is empty"

new_sandbox; public_env
env_set VW_DOMAIN "https://VAULT.donalabs.dev/"
env_set N8N_HOSTNAME "N8N.donalabs.dev"
px check
check "URL case and a trailing slash are tolerated" [ "$RC" -eq 0 ]

# --- check: domains ----------------------------------------------------------
for bad in "https://vault.donalabs.dev" "vault.donalabs.dev:8443" "vault.donalabs.dev/x" \
           "*.donalabs.dev" "vault donalabs.dev" "-vault.donalabs.dev" "vault..donalabs.dev" "vault_1.dev"; do
  new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "$bad"
  px check
  check "refuses CADDY_VAULTWARDEN_DOMAIN='$bad'" [ "$RC" -eq 1 ]
  check "  names the setting and the rule" has "CADDY_VAULTWARDEN_DOMAIN='$bad' is not a bare hostname"
done

new_sandbox; env_set CADDY_N8N_DOMAIN "ai.localhost"
px check
check "refuses one domain for two services" [ "$RC" -eq 1 ]
check "  names the duplicate" has "CADDY_OPENWEBUI_DOMAIN='ai.localhost' is already used"

new_sandbox; env_set CADDY_N8N_DOMAIN "AI.localhost"
px check
check "duplicate detection ignores case" [ "$RC" -eq 1 ]

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN ""
px check
check "an empty domain falls back to the compose default" [ "$RC" -eq 0 ]

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "192.168.1.20"; env_set VW_DOMAIN "http://localhost:8200"
px check
check "an IP address is local (no URL check)" [ "$RC" -eq 0 ]

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "vault.localhost"; env_set VW_DOMAIN "http://whatever"
px check
check "a *.localhost domain does not need a matching URL" [ "$RC" -eq 0 ]

# --- check: public URLs ------------------------------------------------------
mismatch() { # KEY BAD_VALUE EXPECTED_HINT
  new_sandbox; public_env; env_set "$1" "$2"
  px check
  check "refuses $1='$2' on a public domain" [ "$RC" -eq 1 ]
  check "  tells what to set" has "set $1=$3"
}
mismatch VW_DOMAIN "http://localhost:8200" "https://vault.donalabs.dev"
mismatch VW_DOMAIN "http://vault.donalabs.dev" "https://vault.donalabs.dev"
mismatch CALCOM_WEBAPP_URL "http://localhost:3000" "https://cal.donalabs.dev"
mismatch PLAUSIBLE_BASE_URL "https://plausible.donalabs.dev" "https://analytics.donalabs.dev"
mismatch PENPOT_PUBLIC_URI "http://localhost:9001" "https://design.donalabs.dev"
mismatch N8N_WEBHOOK_URL "http://localhost:5678/" "https://n8n.donalabs.dev/"
mismatch N8N_WEBHOOK_URL "https://n8n.donalabs.dev" "https://n8n.donalabs.dev/"
mismatch N8N_HOSTNAME "localhost" "n8n.donalabs.dev"

new_sandbox; public_env
sed -i '/^VW_DOMAIN=/d' "$SB/.env"
px check
check "an unset URL counts as its compose default (refused)" [ "$RC" -eq 1 ]
check "  default shown" has "VW_DOMAIN is 'http://localhost:8200'"

new_sandbox; public_env
env_set VW_DOMAIN "http://localhost:8200"; env_set N8N_HOSTNAME "localhost"
px check
check "every problem is reported, not only the first" has "2 problem(s)"

# Only the public service's URL is checked.
new_sandbox; env_set CADDY_PLAUSIBLE_DOMAIN "analytics.donalabs.dev"; env_set PLAUSIBLE_BASE_URL "https://analytics.donalabs.dev"
px check
check "mixed local/public: only public services need matching URLs" [ "$RC" -eq 0 ]

# --- check: email ------------------------------------------------------------
for bad in "ops" "ops@" "@donalabs.dev" "ops@donalabs" "ops @donalabs.dev" "a@b@donalabs.dev"; do
  new_sandbox; env_set CADDY_ACME_EMAIL "$bad"
  px check
  check "refuses CADDY_ACME_EMAIL='$bad'" [ "$RC" -eq 1 ]
done
for reserved in "you@example.com" "ops@mail.example.org" "root@localhost.localhost"; do
  new_sandbox; env_set CADDY_ACME_EMAIL "$reserved"
  px check
  check "refuses reserved CADDY_ACME_EMAIL='$reserved'" [ "$RC" -eq 1 ]
  check "  says why" has "certificate authorities reject"
done

new_sandbox; public_env; sed -i '/^CADDY_ACME_EMAIL=/d' "$SB/.env"
px check
check "public domains without email still pass" [ "$RC" -eq 0 ]
check "  but warn" has "CADDY_ACME_EMAIL is empty"

new_sandbox
px check
check "local domains without email do not warn" not has "CADDY_ACME_EMAIL is empty"

# --- check: BIND_ADDR --------------------------------------------------------
new_sandbox; public_env; env_set BIND_ADDR "0.0.0.0"
px check
check "public + BIND_ADDR=0.0.0.0 passes" [ "$RC" -eq 0 ]
check "  but warns that services bypass Caddy" has "BIND_ADDR=0.0.0.0 also publishes"

new_sandbox; env_set BIND_ADDR "0.0.0.0"
px check
check "local-only setup does not warn about BIND_ADDR" not has "BIND_ADDR=0.0.0.0"

# --- precedence: shell environment > .env > default --------------------------
new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "https://bad"
PX_ENV=(CADDY_VAULTWARDEN_DOMAIN=vault.localhost)
px check
check "shell environment overrides .env" [ "$RC" -eq 0 ]

new_sandbox
PX_ENV=(CADDY_VAULTWARDEN_DOMAIN="https://bad")
px check
check "a bad value in the shell environment is refused" [ "$RC" -eq 1 ]

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "https://bad"
PX_ENV=(CADDY_VAULTWARDEN_DOMAIN=)
px check
check "an empty shell value overrides .env and falls back to the default" [ "$RC" -eq 0 ]

new_sandbox; printf 'CADDY_VAULTWARDEN_DOMAIN="vault.localhost" # quoted, CRLF\r\n' > "$SB/.env"
px check
check ".env is parsed like Compose (quotes, comment, CRLF)" [ "$RC" -eq 0 ]

# --- up ----------------------------------------------------------------------
new_sandbox; env_set VW_DOMAIN "x"; env_set CADDY_VAULTWARDEN_DOMAIN "https://vault.donalabs.dev"
px up
check "up refuses a failing check" [ "$RC" -eq 1 ]
check "  and never calls docker" [ "$(n_calls)" -eq 0 ]
check "  and tells about --force" has "proxy.sh up --force"

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "https://vault.donalabs.dev"
px up --force
check "up --force starts anyway" [ "$RC" -eq 0 ]
check "  after showing the problems" has "is not a bare hostname"
check "  and runs compose up -d" called "up"

new_sandbox; public_env
px up
check "up with a passing check succeeds" [ "$RC" -eq 0 ]
check "  uses the proxy compose file" called "$SB/proxy/docker-compose.yml"
check "  with the sandbox .env" called "$SB/.env"
check "  detached" called "-d"

new_sandbox; rm "$SB/.env"
px check
check "no .env: refused" [ "$RC" -eq 1 ]
check "  points at generate-secrets.sh" has "generate-secrets.sh"

new_sandbox
px bogus
check "unknown command shows usage" has "usage: ./scripts/proxy.sh {check|up [--force]|down|validate|logs}"
check "  and fails" [ "$RC" -eq 1 ]

# --- validate ----------------------------------------------------------------
new_sandbox; public_env; env_set CADDY_IMAGE_TAG "2.10-alpine"
px validate
check "validate succeeds with the stub" [ "$RC" -eq 0 ]
for v in "CADDY_VAULTWARDEN_DOMAIN=vault.donalabs.dev" "CADDY_CALCOM_DOMAIN=cal.donalabs.dev" \
         "CADDY_PLAUSIBLE_DOMAIN=analytics.donalabs.dev" "CADDY_PENPOT_DOMAIN=design.donalabs.dev" \
         "CADDY_N8N_DOMAIN=n8n.donalabs.dev" "CADDY_OPENWEBUI_DOMAIN=ai.donalabs.dev" \
         "CADDY_ACME_EMAIL_DIRECTIVE=email ops@donalabs.dev"; do
  check "validate passes $v to Caddy" called "$v"
done
check "validate uses CADDY_IMAGE_TAG" called "caddy:2.10-alpine"

new_sandbox
px validate
check "validate with defaults passes the *.localhost domains" called "CADDY_OPENWEBUI_DOMAIN=ai.localhost"
check "  an empty email directive" called "CADDY_ACME_EMAIL_DIRECTIVE="
check "  and the default image" called "caddy:2-alpine"

# --- compose: CADDY_ACME_EMAIL -> email directive ----------------------------
if docker compose version >/dev/null 2>&1; then
  compose_env() { docker compose -f "$REPO/proxy/docker-compose.yml" --env-file "$1" config 2>/dev/null \
                    | sed -n 's/^ *CADDY_ACME_EMAIL_DIRECTIVE: *//p'; }
  printf 'CADDY_ACME_EMAIL=ops@donalabs.dev\n' > "$WORK/with.env"
  printf 'CADDY_ACME_EMAIL=\n' > "$WORK/empty.env"
  : > "$WORK/unset.env"
  check "compose: email set -> 'email <address>'" [ "$(compose_env "$WORK/with.env")" = "email ops@donalabs.dev" ]
  check "compose: email empty -> empty directive" [ "$(compose_env "$WORK/empty.env")" = '""' ]
  check "compose: email unset -> empty directive" [ "$(compose_env "$WORK/unset.env")" = '""' ]
elif [ "${CI:-}" = "true" ]; then
  fail "docker compose is required in CI for the email directive checks"
else
  echo "  skip  docker compose not found (email directive checks)"
fi
check "Caddyfile reads the directive in its global block" \
  grep -qxF $'\t{$CADDY_ACME_EMAIL_DIRECTIVE}' "$REPO/proxy/caddy/Caddyfile"
# shellcheck disable=SC2016  # the literal text '{$CADDY_ACME_EMAIL}' is the pattern
check "Caddyfile has no bare 'email {\$CADDY_ACME_EMAIL}' (breaks when empty)" \
  not grep -qE '^[[:space:]]*email[[:space:]]+\{\$CADDY_ACME_EMAIL\}' "$REPO/proxy/caddy/Caddyfile"

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
