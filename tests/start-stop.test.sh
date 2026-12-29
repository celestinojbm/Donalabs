#!/usr/bin/env bash
# Tests for start.sh, stop.sh and update.sh's guards (no Docker daemon needed):
#
#   * stop.sh never deletes data volumes: `--down -v`, `--down --volumes` and
#     any short-flag cluster holding v are refused before docker is called,
#     while plain stop, stop of named services, `--down`, `--down SERVICE`
#     and harmless flags still reach `docker compose` unchanged.
#   * start.sh and update.sh refuse a .env that still holds a literal GENERATE
#     placeholder (e.g. `cp .env.example .env` instead of generate-secrets.sh),
#     parsed the way Compose reads it (quotes, CRLF, `export`, inline comment);
#     they name only the keys, never print a value, and touch nothing (no
#     network created, nothing started, no backup taken).
#   * start.sh and update.sh warn, before starting anything, when BIND_ADDR
#     publishes the ports beyond this host (resolved like Compose does: shell,
#     then .env, then 127.0.0.1), and start.sh reports the real binding.
#   * The access URLs start.sh prints are resolved the same way, so a port or
#     URL set in the shell shows up as the containers got it.
#   * The happy paths still work: start.sh starts the stack (all or named
#     services) and prints the access URLs.
#
# The scripts run from a copy of the repo (start.sh, stop.sh, update.sh,
# backup.sh stub, scripts/lib.sh) with a docker stub on PATH that logs every
# call, so the exact arguments that would reach Docker can be checked.
#
#   bash tests/start-stop.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
REAL_BASH="$(command -v bash)"

echo "start.sh / stop.sh / update.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

R="$WORK/repo"
mkdir -p "$R/scripts" "$WORK/bin"
cp "$REPO/start.sh" "$REPO/stop.sh" "$REPO/update.sh" "$R/"
cp "$REPO/scripts/lib.sh" "$R/scripts/"
# backup.sh stub: update.sh runs it first; record that it ran.
printf '#!%s\necho backup >> "%s/backup.log"\n' "$REAL_BASH" "$WORK" > "$R/backup.sh"
chmod +x "$R/backup.sh"

# docker stub: logs every call to $WORK/docker.log, one line each. The network
# does not exist until `network create` is called.
cat > "$WORK/bin/docker" <<EOF
#!$REAL_BASH
printf '%s\n' "\$*" >> "$WORK/docker.log"
case "\$1" in
  info) exit 0 ;;
  compose) [ "\$2" = version ] && echo "Docker Compose version v2-stub"; exit 0 ;;
  network)
    case "\$2" in
      inspect) [ -e "$WORK/net" ] ;;
      create)  : > "$WORK/net" ;;
    esac ;;
  image) exit 0 ;;
  *) echo "stub docker: unexpected call: \$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$WORK/bin/docker"
export PATH="$WORK/bin:$PATH"

# A complete .env: every GENERATE of .env.example replaced by a fake secret.
GOOD_ENV="$WORK/good.env"
sed -E "s/^([A-Z0-9_]+)=(['\"]?)GENERATE(['\"]?)$/\1=\2s3cr3t-\1\3/" "$REPO/.env.example" > "$GOOD_ENV"

# run SCRIPT ARGS...: run a script from the sandbox; sets OUT (stdout+stderr),
# RC and LOG (the docker calls it made, the version/info probes left out).
run() {
  local s="$1"; shift
  rm -f "$WORK/docker.log" "$WORK/backup.log" "$WORK/net"
  RC=0
  OUT="$(cd "$WORK" && "$R/$s" "$@" 2>&1)" || RC=$?
  LOG="$(grep -vE '^(info|compose version)$' "$WORK/docker.log" 2>/dev/null || true)"
}
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then pass "$name"; else fail "$name" "rc=$RC; docker calls: ${LOG//$'\n'/ | }; output: ${OUT//$'\n'/ | }"; fi
}
has()    { [[ "$OUT" == *"$1"* ]]; }
logged() { grep -qxF -- "$1" <<<"$LOG"; }
nolog()  { [ -z "$LOG" ]; }

cp "$GOOD_ENV" "$R/.env"

# --- stop.sh: what still works -----------------------------------------------
run stop.sh
check "stop: exit 0"                          [ "$RC" -eq 0 ]
check "stop: runs 'compose stop'"             logged "compose stop"
run stop.sh n8n vaultwarden
check "stop SERVICES: only those"             logged "compose stop n8n vaultwarden"
run stop.sh --down
check "--down: exit 0"                        [ "$RC" -eq 0 ]
check "--down: runs 'compose down' as is"     logged "compose down"
run stop.sh --down n8n
check "--down SERVICE: passed through"        logged "compose down n8n"
run stop.sh --down --remove-orphans -t 30
check "--down with harmless flags: passed"    logged "compose down --remove-orphans -t 30"
run stop.sh --down --rmi local
check "--down --rmi (images, not data): passed" logged "compose down --rmi local"

# --- stop.sh: never deletes volumes ------------------------------------------
for args in "--down -v" "--down --volumes" "--down --volumes=true" "--down -v=true" \
            "--down n8n -v" "--down -tv" "--down --remove-orphans --volumes" "-v" "n8n --volumes"; do
  # shellcheck disable=SC2086  # word splitting of the case is intended
  run stop.sh $args
  check "stop.sh $args: refused (exit 2)"     [ "$RC" -eq 2 ]
  check "stop.sh $args: docker never called"  nolog
  check "stop.sh $args: says why"             has "never deletes data volumes"
done

# --- start.sh: happy path ----------------------------------------------------
run start.sh
check "start: exit 0"                         [ "$RC" -eq 0 ]
check "start: creates the shared network"     logged "network create donalabs_edge"
check "start: runs 'compose up -d'"           logged "compose up -d"
check "start: prints the access URLs"         has "Vaultwarden (passwords)"
run start.sh n8n vaultwarden
check "start SERVICES: only those"            logged "compose up -d n8n vaultwarden"

# --- start.sh / update.sh: BIND_ADDR beyond this host --------------------------
unset BIND_ADDR   # the runner's own value must not leak in
WARNING="published beyond this host"
# bind_env LINE: the good .env with its BIND_ADDR line replaced (or removed).
bind_env() { { grep -v '^BIND_ADDR=' "$GOOD_ENV"; printf '%s\n' "$1"; } > "$R/.env"; }
# compose_ip: the address the real `docker compose` publishes on with that .env.
REAL_DOCKER="$(PATH="${PATH#"$WORK/bin:"}" command -v docker || true)"
if [ -n "$REAL_DOCKER" ] && ! "$REAL_DOCKER" compose version >/dev/null 2>&1; then REAL_DOCKER=""; fi
if [ -z "$REAL_DOCKER" ] && [ "${CI:-}" = true ]; then
  fail "docker compose is available in CI (binding cross-check)"
fi
compose_ip() {
  "$REAL_DOCKER" compose -f "$REPO/services/vaultwarden/docker-compose.yml" --env-file "$R/.env" config \
    | sed -n 's/^ *host_ip: *//p' | tr -d "'\""
}
# bind_case local|exposed ADDR LINE: what start.sh must say with LINE in .env.
bind_case() {
  local want="$1" addr="$2" line="$3" ip
  bind_env "$line"
  run start.sh
  check "start, '${line%$'\r'}': starts"          eval '[ "$RC" -eq 0 ] && logged "compose up -d"'
  if [ "$want" = exposed ]; then
    check "  warns, naming $addr"                 has "BIND_ADDR=$addr: the services' ports are $WARNING"
    check "  the URL list says so"                has "ports bound to $addr: reachable from the network"
    check "  never claims to be local"            not has "this host only"
  else
    check "  no warning"                          not has "$WARNING"
    check "  the URL list says so"                has "ports bound to $addr: this host only"
  fi
  if [ -n "$REAL_DOCKER" ]; then
    ip="$(compose_ip)"
    check "  same address as docker compose ($ip)" [ "$ip" = "$(sed 's/^\[\(.*\)\]$/\1/' <<<"$addr")" ]
  fi
}
not() { ! "$@"; }

bind_case local   127.0.0.1    "BIND_ADDR=127.0.0.1"
bind_case local   127.0.0.1    ""
bind_case local   127.0.0.1    "BIND_ADDR="
bind_case local   127.0.0.1    $'BIND_ADDR="127.0.0.1"\r'
bind_case local   127.0.0.2    "BIND_ADDR=127.0.0.2"
bind_case local   "[::1]"      "BIND_ADDR=[::1]"
bind_case exposed 0.0.0.0      "BIND_ADDR=0.0.0.0"
bind_case exposed 0.0.0.0      "export BIND_ADDR='0.0.0.0'   # LAN"
bind_case exposed 0.0.0.0      "BIND_ADDR: 0.0.0.0"
bind_case exposed 192.168.1.20 "BIND_ADDR=192.168.1.20"
bind_case exposed 128.0.0.1    "BIND_ADDR=128.0.0.1"
bind_case exposed "[::]"       "BIND_ADDR=[::]"

# Open WebUI has no URL setting: its line follows the address it is published on.
while IFS='>' read -r addr host; do
  bind_env "BIND_ADDR=$addr"
  run start.sh
  check "start, BIND_ADDR=$addr: Open WebUI at $host" has "http://$host:3001"
done <<'EOF'
127.0.0.1>localhost
0.0.0.0>localhost
192.168.1.20>192.168.1.20
[::]>[::1]
EOF

# The shell wins over .env, even when empty, as in Compose.
bind_env "BIND_ADDR=127.0.0.1"
export BIND_ADDR=0.0.0.0
run start.sh
check "start, shell 0.0.0.0 over .env 127.0.0.1: warns"   has "$WARNING"
check "  and the URL list uses the shell's value"         has "ports bound to 0.0.0.0"
bind_env "BIND_ADDR=0.0.0.0"
export BIND_ADDR=""
run start.sh
check "start, empty shell value over .env 0.0.0.0: local" eval 'not has "$WARNING" && has "ports bound to 127.0.0.1: this host only"'
unset BIND_ADDR

# The warning comes before anything starts, while Ctrl-C still helps.
run start.sh
check "start, exposed: warns before starting"   eval '[[ "${OUT%%starting all*}" == *"$WARNING"* ]]'
run update.sh n8n
check "update, exposed: warns and still updates" eval '[ "$RC" -eq 0 ] && has "$WARNING" && logged "compose up -d n8n"'
check "update, exposed: warns before the backup" eval '[[ "${OUT%%taking a safety backup*}" == *"$WARNING"* ]]'
bind_env "BIND_ADDR=127.0.0.1"
run update.sh n8n
check "update, local: no warning"               not has "$WARNING"

# --- start.sh: the URL list is what Compose resolved --------------------------
# Same rule as BIND_ADDR, line by line: it prints what Compose resolved for the
# containers it has just started (the shell, then .env, then the default), not
# .env alone. With OPENWEBUI_HOST_PORT=3999 ./start.sh the port is published on
# 3999: a link to .env's port does not open.
cp "$GOOD_ENV" "$R/.env"
unset VW_DOMAIN CALCOM_WEBAPP_URL PLAUSIBLE_BASE_URL PENPOT_PUBLIC_URI N8N_WEBHOOK_URL OPENWEBUI_HOST_PORT
run start.sh
check "start, URLs: .env's own values by default"       eval 'has "http://localhost:8200" && has "http://localhost:3001"'
export OPENWEBUI_HOST_PORT=3999 VW_DOMAIN=https://vault.example.com
run start.sh
check "start, shell port over .env: Open WebUI link"    has "Open WebUI  (AI)          http://localhost:3999"
check "  and never .env's port"                         not has "http://localhost:3001"
check "start, shell URL over .env: Vaultwarden link"    has "Vaultwarden (passwords)   https://vault.example.com"
check "  the lines nobody overrode are unchanged"       eval 'has "http://localhost:3000" && has "http://localhost:5678/"'
{ grep -v '^OPENWEBUI_HOST_PORT=' "$GOOD_ENV"; echo "OPENWEBUI_HOST_PORT=3555"; } > "$R/.env"
export OPENWEBUI_HOST_PORT="" VW_DOMAIN=""
run start.sh
check "start, empty shell values: the defaults, as in Compose" \
  eval 'has "http://localhost:3001" && not has "3555" && has "Vaultwarden (passwords)   http://localhost:8200"'
unset OPENWEBUI_HOST_PORT VW_DOMAIN
run start.sh
check "start, a port only in .env: used"                has "http://localhost:3555"
if [ -n "$REAL_DOCKER" ]; then
  port="$(OPENWEBUI_HOST_PORT=3999 "$REAL_DOCKER" compose -f "$REPO/services/open-webui/docker-compose.yml" \
    --env-file "$R/.env" config | sed -n 's/^ *published: *//p' | tr -d "'\"")"
  check "  same port as docker compose with the shell's value ($port)" [ "$port" = 3999 ]
fi
cp "$GOOD_ENV" "$R/.env"

# --- start.sh / update.sh: placeholder secrets ----------------------------------
# with_line FILE KEY LINE: the good .env with KEY's line replaced by LINE.
with_line() {
  local key="$2" line="$3"
  awk -v k="$key" -v l="$line" 'index($0, k "=") == 1 { print l; next } { print }' "$GOOD_ENV" > "$1"
}

# `cp .env.example .env`: every placeholder still there.
cp "$REPO/.env.example" "$R/.env"
NPH="$(grep -cE "^[A-Z0-9_]+=['\"]?GENERATE['\"]?$" "$REPO/.env.example")"
run start.sh
check "start, .env copied from .env.example: refused (exit 1)" [ "$RC" -eq 1 ]
check "start, copied .env: nothing created or started"         nolog
check "start, copied .env: points at generate-secrets.sh"      has "generate-secrets.sh"
missing=""
while read -r k; do has "$k" || missing="$missing $k"; done \
  < <(sed -nE "s/^([A-Z0-9_]+)=['\"]?GENERATE['\"]?$/\1/p" "$REPO/.env.example")
check "start, copied .env: names all $NPH placeholder keys"    [ -z "$missing" ]

for form in "VW_ADMIN_TOKEN='GENERATE'" 'VW_ADMIN_TOKEN="GENERATE"' "VW_ADMIN_TOKEN=GENERATE" \
            "export VW_ADMIN_TOKEN=GENERATE" "VW_ADMIN_TOKEN = GENERATE" \
            "VW_ADMIN_TOKEN=GENERATE   # fill me" $'VW_ADMIN_TOKEN=GENERATE\r'; do
  with_line "$R/.env" VW_ADMIN_TOKEN "$form"
  run start.sh
  check "start, ${form%$'\r'}$([[ "$form" == *$'\r' ]] && echo ' (CRLF)'): refused" [ "$RC" -eq 1 ]
  check "  ... and names VW_ADMIN_TOKEN, nothing started"           eval 'has VW_ADMIN_TOKEN && nolog'
done

# A later assignment wins, as in Compose: a placeholder fixed further down is fine.
cp "$GOOD_ENV" "$R/.env"
printf 'N8N_DB_PASSWORD=GENERATE\n' >> "$R/.env"
run start.sh
check "start, last assignment is GENERATE: refused" [ "$RC" -eq 1 ]
{ printf 'N8N_DB_PASSWORD=GENERATE\n'; cat "$GOOD_ENV"; } > "$R/.env"
run start.sh
check "start, GENERATE overridden later: starts"    [ "$RC" -eq 0 ]

# Values that merely contain the word are real values.
for v in "GENERATED" "xGENERATE" "GENERATE-me" "'GENERATE x'"; do
  with_line "$R/.env" N8N_DB_PASSWORD "N8N_DB_PASSWORD=$v"
  run start.sh
  check "start, value $v (not the placeholder): starts" [ "$RC" -eq 0 ]
done

# Never prints a secret value, even the real ones next to the placeholder.
with_line "$R/.env" VW_ADMIN_TOKEN "VW_ADMIN_TOKEN=GENERATE"
run start.sh
check "start, refused: prints no secret value" eval '! has s3cr3t-'

cp "$REPO/.env.example" "$R/.env"
run update.sh
check "update, copied .env: refused (exit 1)"           [ "$RC" -eq 1 ]
check "update, copied .env: nothing pulled or started"  nolog
check "update, copied .env: no backup taken"            [ ! -e "$WORK/backup.log" ]
cp "$GOOD_ENV" "$R/.env"
run update.sh n8n
check "update, good .env: backs up, pulls, recreates"   eval '[ "$RC" -eq 0 ] && [ -e "$WORK/backup.log" ] && logged "compose pull n8n" && logged "compose up -d n8n"'

# stop.sh must still work with placeholders (stopping is always safe).
cp "$REPO/.env.example" "$R/.env"
run stop.sh
check "stop, copied .env: still stops"        eval '[ "$RC" -eq 0 ] && logged "compose stop"'

# No .env at all: unchanged behaviour (generate-secrets.sh hint, exit 1).
rm -f "$R/.env"
run start.sh
check "start, no .env: exit 1, nothing started" eval '[ "$RC" -eq 1 ] && nolog && has "generate-secrets.sh"'

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
