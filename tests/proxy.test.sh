#!/usr/bin/env bash
# Tests for scripts/proxy.sh and the proxy's CADDY_ACME_EMAIL wiring:
#   * `check` accepts the shipped defaults and a coherent public setup, and
#     refuses what would leave a public deployment broken (not a bare hostname,
#     a domain shared by two services, a bad or reserved email, public-URL
#     settings that do not point at https://<domain>); local domains
#     (*.localhost, 127.x) never need matching URLs, a LAN or public IP does;
#   * session cookies and URLs left on plain HTTP are refused for a public
#     service: N8N_PROTOCOL other than https, N8N_SECURE_COOKIE other than
#     true, PENPOT_FLAGS with disable-secure-session-cookies (unset or empty
#     counts as the compose default, which has it); disable-email-verification
#     only warns; flags are whole words (split on whitespace or commas, as
#     Penpot does), never globbed;
#   * a public Vaultwarden needs a VW_ADMIN_TOKEN that protects /admin: a `$`
#     Compose would expand (checked against the real `docker compose config`
#     when available) and a short plain-text token are refused, a long one
#     warns, an Argon2 hash or an empty value pass; the token is never printed;
#   * CADDY_BIND_ADDR matches the domains: loopback with a public domain and a
#     network-facing bind with only local domains (which would publish them)
#     are refused, a mix warns; the compose file binds Caddy to it, 127.0.0.1
#     by default;
#   * a moving CADDY_IMAGE_TAG (2-alpine, latest) warns but never fails; an exact
#     version or a digest does not;
#   * settings are read like Compose: shell environment, then .env, then default;
#   * `up` runs the check first and never reaches Docker when it fails, unless
#     --force; `validate` passes Caddy the same domains and email as `up`, by
#     name only (`-e NAME`), so no value shows up in the process list;
#   * the compose file turns CADDY_ACME_EMAIL into the Caddyfile's `email`
#     directive, empty when unset (checked with the real `docker compose config`
#     when it is available, required in CI).
#
# Docker is a stub local to this test that records each call's argv (one
# argument per line) and, next to it, the CADDY_* variables of its environment.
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
called() { grep -qxF -- "$1" "$SB"/calls/[0-9]* 2>/dev/null; }
argv_has() { grep -qF -- "$1" "$SB"/calls/[0-9]* 2>/dev/null; }
called_env() { grep -qxF -- "$1" "$SB"/calls/env.* 2>/dev/null; }
n_calls() { find "$SB/calls" -type f -name '[0-9]*' | wc -l | tr -d ' '; }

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
n=$(( $(find "$dir" -type f -name '[0-9]*' | wc -l) + 1 ))
printf '%s\n' "$@" > "$dir/$n"
env | grep '^CADDY_' | sort > "$dir/env.$n" || true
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
  env_set CADDY_BIND_ADDR 0.0.0.0
  env_set VW_DOMAIN "https://vault.$d"
  env_set CALCOM_WEBAPP_URL "https://cal.$d"
  env_set PLAUSIBLE_BASE_URL "https://analytics.$d"
  env_set PENPOT_PUBLIC_URI "https://design.$d"
  env_set N8N_WEBHOOK_URL "https://n8n.$d/"
  env_set N8N_HOSTNAME "n8n.$d"
  env_set N8N_PROTOCOL https
  env_set N8N_SECURE_COOKIE true
  env_set PENPOT_FLAGS "enable-registration enable-login-with-password enable-prepl-server enable-mcp"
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
      -u CADDY_BIND_ADDR -u CADDY_ACME_EMAIL_DIRECTIVE \
      -u N8N_PROTOCOL -u N8N_SECURE_COOKIE -u PENPOT_FLAGS -u VW_ADMIN_TOKEN \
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
check "  with Caddy on 127.0.0.1 only" has "Caddy on 127.0.0.1 only"
check "check never calls docker" [ "$(n_calls)" -eq 0 ]

new_sandbox; cp "$REPO/.env.example" "$SB/.env"
px check
check ".env.example passes the check" [ "$RC" -eq 0 ]

new_sandbox; public_env
px check
check "a coherent public setup passes" [ "$RC" -eq 0 ]
check "public setup reminds about DNS and ports" has "open ports 80/443"
check "public Cal.com warns about the image rebuild" has "NEXT_PUBLIC_WEBAPP_URL=https://cal.donalabs.dev"
check "no email-verification warning without the flag" not has "disable-email-verification"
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

new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "127.0.0.2"; env_set VW_DOMAIN "http://localhost:8200"
px check
check "a 127.x address is local (no URL check)" [ "$RC" -eq 0 ]

# A LAN or public IP is reached from other machines: it is not local.
new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "192.168.1.20"; env_set CADDY_BIND_ADDR 0.0.0.0
env_set VW_DOMAIN "http://localhost:8200"
px check
check "a LAN IP is not local: its URL must match" [ "$RC" -eq 1 ]
check "  tells what to set" has "set VW_DOMAIN=https://192.168.1.20"
new_sandbox; env_set CADDY_VAULTWARDEN_DOMAIN "203.0.113.7"
px check
check "a public IP with the default loopback bind is refused" [ "$RC" -eq 1 ]
check "  says it is unreachable" has "CADDY_BIND_ADDR=127.0.0.1: Caddy would listen on this host only"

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
env_set CADDY_BIND_ADDR 0.0.0.0
px check
check "mixed local/public: only public services need matching URLs" [ "$RC" -eq 0 ]
check "  but warns that the local names are reachable from the network" \
  has "the local domains vault.localhost cal.localhost design.localhost n8n.localhost ai.localhost are reachable from the network"

# --- check: session cookies and protocol on public domains -------------------
mismatch N8N_PROTOCOL "http" "https"
mismatch N8N_PROTOCOL "HTTPS" "https"
mismatch N8N_SECURE_COOKIE "false" "true"
mismatch N8N_SECURE_COOKIE "TRUE" "true"
mismatch N8N_SECURE_COOKIE "yes" "true"
mismatch N8N_SECURE_COOKIE "" "true"

for k in N8N_PROTOCOL N8N_SECURE_COOKIE; do
  new_sandbox; public_env; sed -i "/^$k=/d" "$SB/.env"
  px check
  check "unset $k counts as its compose default (refused)" [ "$RC" -eq 1 ]
  check "  names it" has "$k is '"
done

new_sandbox; public_env; env_set N8N_SECURE_COOKIE false
PX_ENV=(N8N_SECURE_COOKIE=true)
px check
check "N8N_SECURE_COOKIE from the shell environment overrides .env" [ "$RC" -eq 0 ]
new_sandbox; public_env
PX_ENV=(N8N_SECURE_COOKIE=false)
px check
check "N8N_SECURE_COOKIE=false in the shell environment is refused" [ "$RC" -eq 1 ]

penpot_refused() { # LABEL FLAGS
  new_sandbox; public_env; env_set PENPOT_FLAGS "$2"
  px check
  check "refuses PENPOT_FLAGS $1 on a public domain" [ "$RC" -eq 1 ]
  check "  says to remove disable-secure-session-cookies" has "PENPOT_FLAGS has disable-secure-session-cookies but its domain is public"
}
penpot_refused "with disable-secure-session-cookies" "enable-login-with-password disable-secure-session-cookies"
penpot_refused "with both enable- and disable-secure-session-cookies" \
  "enable-secure-session-cookies enable-login-with-password disable-secure-session-cookies"
penpot_refused "separated by tabs and extra spaces" $'enable-login-with-password\t  disable-secure-session-cookies  '
penpot_refused "separated by commas (Penpot splits on [\\s,]+)" "enable-login-with-password,disable-secure-session-cookies"
penpot_refused "separated by comma and space" "enable-login-with-password, disable-secure-session-cookies,enable-mcp"
penpot_refused "empty (compose default has the flag)" ""

new_sandbox; public_env; sed -i '/^PENPOT_FLAGS=/d' "$SB/.env"
px check
check "unset PENPOT_FLAGS counts as the compose default (refused)" [ "$RC" -eq 1 ]
check "  and warns about its disable-email-verification" has "PENPOT_FLAGS has disable-email-verification: on design.donalabs.dev"

new_sandbox; public_env; env_set PENPOT_FLAGS "enable-login-with-password disable-secure-session-cookies-x xdisable-secure-session-cookies"
px check
check "PENPOT_FLAGS: only the whole word counts" [ "$RC" -eq 0 ]

# A glob in the value must not be expanded against the current directory.
new_sandbox; public_env; env_set PENPOT_FLAGS "enable-login-with-password *"
mkdir "$SB/globdir"; : > "$SB/globdir/disable-secure-session-cookies"
pushd "$SB/globdir" >/dev/null
px check
popd >/dev/null
check "PENPOT_FLAGS '*' is not globbed into file names" [ "$RC" -eq 0 ]

new_sandbox; public_env; env_set PENPOT_FLAGS "enable-login-with-password disable-email-verification"
px check
check "disable-email-verification on a public domain still passes" [ "$RC" -eq 0 ]
check "  but warns and points at SMTP" has "remove it once PENPOT_SMTP_* sends mail"

# Only public services are checked: local domains keep their HTTP-friendly
# defaults (they are reached over http://localhost too).
new_sandbox
env_set N8N_PROTOCOL http; env_set N8N_SECURE_COOKIE false
env_set PENPOT_FLAGS "enable-login-with-password disable-email-verification disable-secure-session-cookies"
px check
check "local n8n/Penpot domains with HTTP cookie settings pass" [ "$RC" -eq 0 ]
check "  without the email-verification warning" not has "disable-email-verification"

new_sandbox; env_set CADDY_BIND_ADDR 0.0.0.0
env_set CADDY_PENPOT_DOMAIN design.donalabs.dev; env_set PENPOT_PUBLIC_URI https://design.donalabs.dev
env_set PENPOT_FLAGS "enable-login-with-password"; env_set N8N_SECURE_COOKIE false; env_set N8N_PROTOCOL http
px check
check "public Penpot + local n8n: n8n cookie settings are not checked" [ "$RC" -eq 0 ]

new_sandbox; env_set CADDY_BIND_ADDR 0.0.0.0
env_set CADDY_N8N_DOMAIN n8n.donalabs.dev; env_set N8N_WEBHOOK_URL https://n8n.donalabs.dev/
env_set N8N_HOSTNAME n8n.donalabs.dev; env_set N8N_PROTOCOL https; env_set N8N_SECURE_COOKIE true
px check
check "public n8n + local Penpot: Penpot's default flags are not checked" [ "$RC" -eq 0 ]

new_sandbox; public_env
env_set N8N_PROTOCOL http; env_set N8N_SECURE_COOKIE false; sed -i '/^PENPOT_FLAGS=/d' "$SB/.env"
px check
check "all three cookie/protocol problems are reported together" has "3 problem(s)"

new_sandbox; public_env; env_set N8N_SECURE_COOKIE false
px up
check "up refuses a public n8n without a Secure cookie" [ "$RC" -eq 1 ]
check "  and never calls docker" [ "$(n_calls)" -eq 0 ]

# The default proxy.sh assumes for PENPOT_FLAGS is the compose default.
# shellcheck disable=SC2016  # the literal text ${PENPOT_FLAGS:-...} is the pattern
compose_defaults="$(sed -n 's/^ *PENPOT_FLAGS: \${PENPOT_FLAGS:-\(.*\)}$/\1/p' "$REPO/services/penpot/docker-compose.yml" | sort -u)"
script_default="$(sed -n 's/^PENPOT_DEFAULT_FLAGS="\(.*\)"$/\1/p' "$REPO/scripts/proxy.sh")"
same_default() { [ -n "$script_default" ] && [ "$compose_defaults" = "$script_default" ]; }
check "PENPOT_DEFAULT_FLAGS matches the penpot compose default" same_default

# --- check: Vaultwarden admin token -------------------------------------------
# shellcheck disable=SC2016  # literal $ on purpose, here and in the forms below
HASH='$argon2id$v=19$m=65540,t=3,p=4$c2FsdHNhbHQ$aGFzaGhhc2g'
DOUBLED="${HASH//\$/\$\$}"
ESCAPED="${HASH//\$/\\\$}"
BACKSLASHED="${HASH//\$/\\\\\$}"   # `\\$`: an escaped backslash, then a live $
TOKEN48="Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4"

# .env forms that hand Vaultwarden the hash as written, and forms that do not.
HASH_OK=("'$HASH'" "'$HASH' # hashed" "$DOUBLED" "\"$ESCAPED\"" "\"$DOUBLED\"" "\"$ESCAPED\" # costs \$5")
HASH_BROKEN=("$HASH" "\"$HASH\"" "$HASH # hashed" "\"$BACKSLASHED\"")
# Kept literal with its `$$`, so not a hash for Vaultwarden: plain text.
HASH_NOT=("'$DOUBLED'")

for form in "${HASH_OK[@]}"; do
  new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$form"
  px check
  check "public: accepts VW_ADMIN_TOKEN=$form" [ "$RC" -eq 0 ]
  check "  without a warning about it" not has "VW_ADMIN_TOKEN"
done
for form in "${HASH_BROKEN[@]}"; do
  new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$form"
  px check
  check "public: refuses VW_ADMIN_TOKEN=$form" [ "$RC" -eq 1 ]
  check "  says to single-quote it" has "Write VW_ADMIN_TOKEN='...' in .env"
  check "  as the only problem" has "1 problem(s)"
  check "  without printing it" not has "c2FsdHNhbHQ"
done

for form in "${HASH_NOT[@]}"; do
  new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$form"
  px check
  check "public: VW_ADMIN_TOKEN=$form is not taken for a hash" has "VW_ADMIN_TOKEN is in plain text"
  check "  without printing it" not has "c2FsdHNhbHQ"
done
new_sandbox; public_env
PX_ENV=(VW_ADMIN_TOKEN="$DOUBLED")
px check
check "public: nor is a doubled hash from the shell environment" has "VW_ADMIN_TOKEN is in plain text"

new_sandbox; public_env; printf 'export VW_ADMIN_TOKEN = %s\r\n' "$HASH" >> "$SB/.env"
px check
check "public: an unquoted hash is seen with export, spaces and CRLF" has "outside single quotes"

new_sandbox; public_env; printf "VW_ADMIN_TOKEN: '%s'\n" "$HASH" >> "$SB/.env"
px check
check "public: a quoted hash after 'KEY:' is accepted" [ "$RC" -eq 0 ]
new_sandbox; public_env; printf 'VW_ADMIN_TOKEN: %s\n' "$HASH" >> "$SB/.env"
px check
check "public: an unquoted hash after 'KEY:' is refused" has "Write VW_ADMIN_TOKEN='...' in .env"
new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$HASH"; env_set VW_ADMIN_TOKEN "'$HASH'"
px check
check "public: the last assignment decides (fixed below)" [ "$RC" -eq 0 ]
new_sandbox; public_env; env_set VW_ADMIN_TOKEN "'$HASH'"; env_set VW_ADMIN_TOKEN "$HASH"
px check
check "public: the last assignment decides (broken below)" [ "$RC" -eq 1 ]

new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$HASH"
PX_ENV=(VW_ADMIN_TOKEN="$HASH")
px check
check "public: a hash from the shell environment is never expanded" [ "$RC" -eq 0 ]

for short in "hunter2-secret" "'GENERATE'" "nineteen-characters"; do
  new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$short"
  px check
  check "public: refuses the short plain-text token $short" [ "$RC" -eq 1 ]
  check "  says why" has "shorter than 20 characters but https://vault.donalabs.dev/admin is public"
  check "  without printing it" not has "${short//\'/}"
done
new_sandbox; public_env; env_set VW_ADMIN_TOKEN "exactly-20-character"
px check
check "public: a 20-character token passes" [ "$RC" -eq 0 ]

new_sandbox; public_env; env_set VW_ADMIN_TOKEN "'$TOKEN48'"
px check
check "public: the generated random token passes" [ "$RC" -eq 0 ]
check "  but warns that it is in plain text" has "VW_ADMIN_TOKEN is in plain text"
check "  without printing it" not has "$TOKEN48"

new_sandbox; public_env; env_set VW_ADMIN_TOKEN ""
px check
check "public: an empty token (/admin disabled) passes" [ "$RC" -eq 0 ]
check "  without a warning" not has "VW_ADMIN_TOKEN"

new_sandbox; env_set VW_ADMIN_TOKEN "hunter2"
px check
check "a local Vaultwarden is not checked for its token" [ "$RC" -eq 0 ]
new_sandbox; public_env; env_set CADDY_VAULTWARDEN_DOMAIN vault.localhost; env_set VW_ADMIN_TOKEN "hunter2"
px check
check "nor when only other services are public" not has "VW_ADMIN_TOKEN"

new_sandbox; public_env; env_set VW_ADMIN_TOKEN "$HASH"
px up
check "up refuses a hash Compose would expand" [ "$RC" -eq 1 ]
check "  and never calls docker" [ "$(n_calls)" -eq 0 ]

# The forms above, as the real Compose hands them to Vaultwarden (`config`
# prints every literal $ as $$).
if docker compose version >/dev/null 2>&1; then
  vw_token() {
    printf 'VW_ADMIN_TOKEN=%s\n' "$1" > "$WORK/vw.env"
    env -u VW_ADMIN_TOKEN docker compose -f "$REPO/services/vaultwarden/docker-compose.yml" \
      --env-file "$WORK/vw.env" config 2>/dev/null | sed -n 's/^ *ADMIN_TOKEN: *//p'
  }
  for form in "${HASH_OK[@]}"; do
    check "compose: hands over the hash from $form" [ "$(vw_token "$form")" = "$DOUBLED" ]
  done
  for form in "${HASH_BROKEN[@]}"; do
    # shellcheck disable=SC1003  # a literal backslash
    check "compose: mangles the hash from $form" [ "$(vw_token "$form" | tr -d '\\')" = "=19=65540,t=3,p=4" ]
  done
  for form in "${HASH_NOT[@]}"; do
    check "compose: hands over $form with its \$\$" [ "$(vw_token "$form")" = "${DOUBLED//\$/\$\$}" ]
  done
elif [ "${CI:-}" = "true" ]; then
  fail "docker compose is required in CI for the VW_ADMIN_TOKEN checks"
else
  echo "  skip  docker compose not found (VW_ADMIN_TOKEN forms)"
fi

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

# --- check: CADDY_BIND_ADDR (where Caddy listens) -----------------------------
new_sandbox; env_set CADDY_BIND_ADDR 0.0.0.0
px check
check "local-only domains + CADDY_BIND_ADDR=0.0.0.0 is refused (would publish them)" [ "$RC" -eq 1 ]
check "  names what would be exposed" has "anyone who reaches this host can open vault.localhost cal.localhost"
check "  and the fix" has "Set CADDY_BIND_ADDR=127.0.0.1"
new_sandbox; env_set CADDY_BIND_ADDR 192.168.1.5
px check
check "local-only domains + a LAN bind is refused too" [ "$RC" -eq 1 ]
new_sandbox; env_set CADDY_BIND_ADDR 127.0.0.1
px check
check "local-only domains + CADDY_BIND_ADDR=127.0.0.1 pass" [ "$RC" -eq 0 ]

new_sandbox; public_env; sed -i '/^CADDY_BIND_ADDR=/d' "$SB/.env"
px check
check "public domains with the default (loopback) bind are refused" [ "$RC" -eq 1 ]
check "  tells to set CADDY_BIND_ADDR=0.0.0.0" has "set CADDY_BIND_ADDR=0.0.0.0"
new_sandbox; public_env; env_set CADDY_BIND_ADDR 127.0.0.1
px check
check "public domains with CADDY_BIND_ADDR=127.0.0.1 are refused" [ "$RC" -eq 1 ]
new_sandbox; public_env
px check
check "an all-public setup does not warn about local domains" not has "are reachable from the network"

for bad in "localhost" "::" "[::]" "0.0.0.0:80" "all"; do
  new_sandbox; public_env; env_set CADDY_BIND_ADDR "$bad"
  px check
  check "refuses CADDY_BIND_ADDR='$bad'" [ "$RC" -eq 1 ]
  check "  says it must be an IPv4 address" has "CADDY_BIND_ADDR='$bad' is not an IPv4 address"
done

new_sandbox; env_set CADDY_BIND_ADDR 0.0.0.0
px up
check "up refuses to publish local-only domains" [ "$RC" -eq 1 ]
check "  and never calls docker" [ "$(n_calls)" -eq 0 ]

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

# --- check: CADDY_IMAGE_TAG --------------------------------------------------
MOVING="is a moving tag"
for tag in latest alpine 2 2-alpine 2.11 2.11-alpine 2.11.9x "2-alpine@sha256:abc"; do
  new_sandbox; env_set CADDY_IMAGE_TAG "$tag"
  px check
  check "CADDY_IMAGE_TAG=$tag warns" has "CADDY_IMAGE_TAG='$tag' $MOVING"
  check "  without failing the check" [ "$RC" -eq 0 ]
done
digest="sha256:$(printf 'a%.0s' {1..64})"
for tag in 2.11.9 2.11.9-alpine v2.11.9 2.12.0-beta.1-alpine "2-alpine@$digest" "2.11.9-alpine@$digest"; do
  new_sandbox; env_set CADDY_IMAGE_TAG "$tag"
  px check
  check "CADDY_IMAGE_TAG=$tag does not warn" not has "$MOVING"
done
new_sandbox
px check
check "unset CADDY_IMAGE_TAG (exact default) does not warn" not has "$MOVING"
new_sandbox; cp "$REPO/.env.example" "$SB/.env"
px check
check ".env.example does not warn about the tag" not has "$MOVING"
PX_ENV=(CADDY_IMAGE_TAG=2-alpine)
px check
check "a moving tag from the shell warns too, as Compose would use it" has "$MOVING"
new_sandbox; public_env; env_set CADDY_IMAGE_TAG 2-alpine
px up
check "up with a moving tag warns" has "$MOVING"
check "  and still starts Caddy" called "up"

# --- validate ----------------------------------------------------------------
new_sandbox; public_env; env_set CADDY_IMAGE_TAG "2.10-alpine"
px validate
check "validate succeeds with the stub" [ "$RC" -eq 0 ]
for v in "CADDY_VAULTWARDEN_DOMAIN=vault.donalabs.dev" "CADDY_CALCOM_DOMAIN=cal.donalabs.dev" \
         "CADDY_PLAUSIBLE_DOMAIN=analytics.donalabs.dev" "CADDY_PENPOT_DOMAIN=design.donalabs.dev" \
         "CADDY_N8N_DOMAIN=n8n.donalabs.dev" "CADDY_OPENWEBUI_DOMAIN=ai.donalabs.dev" \
         "CADDY_ACME_EMAIL=ops@donalabs.dev" "CADDY_ACME_EMAIL_DIRECTIVE=email ops@donalabs.dev"; do
  check "validate passes $v to Caddy" called_env "$v"
  check "  by name only (-e ${v%%=*})" called "${v%%=*}"
done
check "validate uses CADDY_IMAGE_TAG" called "caddy:2.10-alpine"
check "no value reaches docker's argv (visible in ps): email" not argv_has "ops@donalabs.dev"
check "no value reaches docker's argv (visible in ps): domains" not argv_has "donalabs.dev"

new_sandbox
px validate
check "validate with defaults passes the *.localhost domains" called_env "CADDY_OPENWEBUI_DOMAIN=ai.localhost"
check "  an empty email directive" called_env "CADDY_ACME_EMAIL_DIRECTIVE="
check "  and the default image" called "caddy:2.11.9-alpine"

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
  # Caddy's published ports follow CADDY_BIND_ADDR, loopback by default.
  host_ips() { docker compose -f "$REPO/proxy/docker-compose.yml" --env-file "$1" config 2>/dev/null \
                 | sed -n 's/^ *host_ip: *//p' | sort | uniq -c | tr -s ' ' | sed 's/^ //'; }
  printf 'CADDY_BIND_ADDR=0.0.0.0\n' > "$WORK/bind.env"
  printf 'CADDY_BIND_ADDR=\n' > "$WORK/bindempty.env"
  check "compose: unset CADDY_BIND_ADDR binds 80, 443, 443/udp to 127.0.0.1" [ "$(host_ips "$WORK/unset.env")" = "3 127.0.0.1" ]
  check "compose: empty CADDY_BIND_ADDR still binds to 127.0.0.1" [ "$(host_ips "$WORK/bindempty.env")" = "3 127.0.0.1" ]
  check "compose: CADDY_BIND_ADDR=0.0.0.0 binds all three to 0.0.0.0" [ "$(host_ips "$WORK/bind.env")" = "3 0.0.0.0" ]
  check "compose: .env.example binds to 127.0.0.1" [ "$(host_ips "$REPO/.env.example")" = "3 127.0.0.1" ]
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
