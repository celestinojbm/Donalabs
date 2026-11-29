#!/usr/bin/env bash
# Tests for Open WebUI's CORS_ALLOW_ORIGIN as the compose files render it:
#   * the default is NOT "*": it is the host port on localhost and 127.0.0.1
#     plus the Caddy domain over HTTPS, and follows OPENWEBUI_HOST_PORT and
#     CADDY_OPENWEBUI_DOMAIN when those change,
#   * an explicit OPENWEBUI_CORS_ALLOW_ORIGIN is passed through verbatim, and
#     the empty value shipped in .env.example falls back to the default,
#   * every default entry passes the check Open WebUI v0.10.2 runs at start-up
#     (backend/open_webui/config.py validate_cors_origin: urlparse scheme is
#     http/https and netloc is non-empty; it raises ValueError otherwise, so a
#     bad entry stops the container, and the same list gates Socket.IO),
#   * the root compose (which includes the service) renders the same value.
#
# Uses the real `docker compose config`: a client-side parse, no daemon, no
# pull. Without docker compose the test is skipped locally; in CI (CI=true) a
# missing docker compose is a failure, never a skip.
#
#   bash tests/open-webui-cors.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "open-webui CORS_ALLOW_ORIGIN"

if ! docker compose version >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  if [ "${CI:-}" = "true" ]; then
    echo "  FAIL  docker compose and python3 are required; this test must run in CI"
    exit 1
  fi
  echo "  skip  docker compose or python3 not found"
  exit 0
fi

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The shell environment overrides --env-file in compose: drop anything the
# caller (or CI) might have exported so only the env file below counts.
CLEAN_ENV=(env -u OPENWEBUI_CORS_ALLOW_ORIGIN -u OPENWEBUI_HOST_PORT -u CADDY_OPENWEBUI_DOMAIN)

# env_from_example [KEY=VALUE ...] -> path of an env file: .env.example with
# the given keys replaced (or appended when absent).
env_from_example() {
  local f="$WORK/env.$RANDOM$RANDOM" kv key
  cp "$REPO/.env.example" "$f"
  for kv in "$@"; do
    key="${kv%%=*}"
    grep -v "^${key}=" "$f" > "$f.tmp" || true
    printf '%s\n' "$kv" >> "$f.tmp"
    mv "$f.tmp" "$f"
  done
  echo "$f"
}

# cors <env-file> [root] -> CORS_ALLOW_ORIGIN of the open-webui service as
# rendered by the service compose (default) or by the root compose.
cors() {
  local envf="$1" file="$REPO/services/open-webui/docker-compose.yml"
  [ "${2:-}" = root ] && file="$REPO/docker-compose.yml"
  "${CLEAN_ENV[@]}" docker compose -f "$file" --env-file "$envf" config --format json 2>"$WORK/err" \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["services"]["open-webui"]["environment"]["CORS_ALLOW_ORIGIN"])' \
    || { cat "$WORK/err" >&2; echo "<render failed>"; }
}

# invalid_origins <list> -> the entries Open WebUI v0.10.2 would reject at
# start-up (one per line; empty when all pass). "*" alone is its wildcard.
invalid_origins() {
  python3 -I -c '
import sys
from urllib.parse import urlparse
origins = sys.argv[1].split(";")
if origins != ["*"]:
    for o in origins:
        u = urlparse(o)
        if u.scheme not in ("http", "https") or not u.netloc:
            print(repr(o))
' "$1"
}

DEFAULT_ENV="$(env_from_example)"
DEFAULT="$(cors "$DEFAULT_ENV")"

eq "default from .env.example: localhost, 127.0.0.1 and the Caddy domain" \
   "http://localhost:3001;http://127.0.0.1:3001;https://ai.localhost" "$DEFAULT"
if [[ "$DEFAULT" == http* ]] && [[ "$DEFAULT" != *"*"* ]]; then
  pass "default has no wildcard"
else
  fail "default has no wildcard" "got '$DEFAULT'"
fi
eq "every default entry passes Open WebUI's start-up validation" "" "$(invalid_origins "$DEFAULT")"

eq ".env.example ships OPENWEBUI_CORS_ALLOW_ORIGIN empty (so the default applies)" \
   "OPENWEBUI_CORS_ALLOW_ORIGIN=" "$(grep '^OPENWEBUI_CORS_ALLOW_ORIGIN=' "$REPO/.env.example")"

MOVED="$(cors "$(env_from_example OPENWEBUI_HOST_PORT=4000 CADDY_OPENWEBUI_DOMAIN=ai.example.com)")"
eq "default follows OPENWEBUI_HOST_PORT and CADDY_OPENWEBUI_DOMAIN" \
   "http://localhost:4000;http://127.0.0.1:4000;https://ai.example.com" "$MOVED"
eq "moved default still passes validation" "" "$(invalid_origins "$MOVED")"

# Variables absent from the env file entirely (an .env older than this change).
OLD_ENV="$WORK/env.old"
grep -v -E '^(OPENWEBUI_CORS_ALLOW_ORIGIN|OPENWEBUI_HOST_PORT|CADDY_OPENWEBUI_DOMAIN)=' "$REPO/.env.example" > "$OLD_ENV"
eq "older .env without the variables still gets the restricted default" \
   "http://localhost:3001;http://127.0.0.1:3001;https://ai.localhost" "$(cors "$OLD_ENV")"

CUSTOM="https://ai.example.com;http://192.168.1.10:3001"
eq "explicit OPENWEBUI_CORS_ALLOW_ORIGIN is passed through verbatim" \
   "$CUSTOM" "$(cors "$(env_from_example "OPENWEBUI_CORS_ALLOW_ORIGIN=$CUSTOM")")"

# Compare with the literal, not with $DEFAULT: if both renders failed they
# would match each other ("<render failed>") and the check would pass.
eq "root compose renders the same default" \
   "http://localhost:3001;http://127.0.0.1:3001;https://ai.localhost" "$(cors "$DEFAULT_ENV" root)"

# The validator helper itself must catch what would crash the container, or
# the checks above prove nothing.
eq "validator rejects a bare host"        "'ai.example.com'" "$(invalid_origins "ai.example.com")"
eq "validator rejects a trailing ';'"     "''"               "$(invalid_origins "https://a.example;")"
eq "validator rejects a non-http scheme"  "'ftp://a.example'" "$(invalid_origins "ftp://a.example")"
eq "validator accepts the lone wildcard"  ""                 "$(invalid_origins "*")"

echo
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
