#!/usr/bin/env bash
# Tests for scripts/health.sh: what it prints in the HTTP column and, above all,
# its exit status, which is what cron or a deploy script acts on.
#
# Uses the REAL curl against a throwaway local HTTP server (python3), because the
# bug this guards against lives in how curl reports codes and exit statuses:
# `curl -f ... -w '%{http_code}' || echo 000` printed "503000" / "000000".
# Docker is a small stub local to this test (`compose ps`, `compose config`,
# `ps -a`, `info` and `exec`), and so is `df`; section 7 also reads the repo's compose files with the
# real `docker compose config` (client side, no daemon).
#
# Needs python3 (preinstalled on the GitHub ubuntu runners). Locally it is
# optional: without it the test is skipped, but in CI (CI=true) a missing
# python3 is a failure, never a skip.
#
#   bash tests/health.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "health.sh"

if ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  if [ "${CI:-}" = "true" ]; then
    echo "  FAIL  python3 and curl are required; this test must run in CI"
    exit 1
  fi
  echo "  skip  python3 or curl not found"
  exit 0
fi

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
not() { ! "$@"; }

# Every probe follows these: the runner's own values must not leak in.
unset BIND_ADDR VW_HOST_PORT CALCOM_HOST_PORT PLAUSIBLE_HOST_PORT PENPOT_HOST_PORT N8N_HOST_PORT OPENWEBUI_HOST_PORT

WORK="$(mktemp -d)"
SERVER_PID="" SERVER2_PID=""
cleanup() {
  [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
  [ -z "$SERVER2_PID" ] || kill "$SERVER2_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- local HTTP server -------------------------------------------------------
# Answers each path with the status code listed in $WORK/status ("path code"
# per line, re-read on every request); unlisted paths get 200. A line
# "auth path TOKEN" makes that path answer 401 unless the request carries
# "Authorization: Bearer TOKEN". Every request is logged to $WORK/status.log
# as "path<TAB>authorization header".
cat > "$WORK/server.py" <<'PY'
import http.server, sys
status_file, port_file, bind = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        code = 200
        auth = self.headers.get("Authorization", "")
        with open(status_file + ".log", "a") as log:
            log.write(self.path + "\t" + auth + "\n")
        with open(status_file) as f:
            for line in f:
                parts = line.split()
                if len(parts) == 2 and parts[0] == self.path:
                    code = int(parts[1])
                if len(parts) == 3 and parts[0] == "auth" and parts[1] == self.path:
                    code = 200 if auth == "Bearer " + parts[2] else 401
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer((bind, 0), H)
with open(port_file + ".tmp", "w") as f:
    f.write(str(srv.server_address[1]))
import os; os.rename(port_file + ".tmp", port_file)
srv.serve_forever()
PY
: > "$WORK/status"
python3 -I "$WORK/server.py" "$WORK/status" "$WORK/port" 127.0.0.1 &
SERVER_PID=$!
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
[ -s "$WORK/port" ] || { echo "  FAIL  local HTTP server did not start"; exit 1; }
PORT="$(cat "$WORK/port")"

# A port with nothing listening: bind one, then release it.
DEAD_PORT="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

# Every always-on container of the stub's config.yml running.
ALL_UP=$'donalabs-app|running|Up 2 hours\ndonalabs-cache|running|Up 2 hours (healthy)\ndonalabs-unnamed-1|running|Up 2 hours'

# --- sandbox -----------------------------------------------------------------
new_sandbox() {
  SB="$WORK/sb.$RANDOM$RANDOM"
  mkdir -p "$SB/scripts" "$SB/bin"
  cp "$REPO/scripts/health.sh" "$REPO/scripts/lib.sh" "$SB/scripts/"
  # Every service on the local server; the health paths tell them apart.
  cat > "$SB/.env" <<EOF
VW_HOST_PORT=$PORT
CALCOM_HOST_PORT=$PORT
PLAUSIBLE_HOST_PORT=$PORT
PENPOT_HOST_PORT=$PORT
N8N_HOST_PORT=$PORT
OPENWEBUI_HOST_PORT=$PORT
EOF
  # What `docker compose config` resolves to: two always-on services, a one-shot
  # job and one with no container_name (Compose names it <project>-<service>-1).
  cat > "$SB/config.yml" <<'YML'
name: donalabs
services:
  app:
    container_name: donalabs-app
    environment:
      container_name: decoy-env
      restart: "no"
    restart: unless-stopped
  cache:
    restart: always
    container_name: donalabs-cache
  init:
    container_name: donalabs-init
    restart: "no"
  nopolicy:
    container_name: donalabs-nopolicy
  unnamed:
    restart: unless-stopped
networks:
  edge:
    name: donalabs_edge
    restart: always
YML
  # docker stub: `compose ps --format` with .State prints $FAKE_PS (one
  # "name state health" per line); any other compose call prints a table.
  cat > "$SB/bin/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  # `docker info --format ...`: RAM, engine host, driver status, security
  # options, data root. FAKE_ENGINE: the engine host; FAKE_INFO_FAIL: no answer.
  info)
    [ "${2:-}" = --format ] || exit 0
    [ -z "${FAKE_INFO_FAIL:-}" ] || exit 1
    printf '%s\n' 16000000000 "${FAKE_ENGINE:-$(uname -n)}" "${FAKE_DRIVERS:-extfs true}" "name=seccomp" "/fake/docker data" ;;
  compose)
    [ "${2:-}" = "version" ] && { echo "Docker Compose version v2-stub"; exit 0; }
    if [ "${2:-}" = "ps" ]; then
      case "$*" in
        *'{{.State}}'*)
          [ -z "${FAKE_PS_FAIL:-}" ] || { echo "template: unknown field" >&2; exit 1; }
          [ -z "${FAKE_PS:-}" ] || printf '%s\n' "$FAKE_PS" ;;
        *) echo "NAME STATUS" ;;
      esac
    fi
    if [ "${2:-}" = "config" ]; then
      [ -z "${FAKE_CONFIG_FAIL:-}" ] || { echo "invalid compose file" >&2; exit 1; }
      cat "$(dirname "$0")/../config.yml"
    fi
    exit 0 ;;
  # `docker ps -a --format NAME|STATE|STATUS`: $FAKE_ALL. Without -a the real
  # one hides stopped containers, so the stub refuses it.
  ps)
    [ "${2:-}" = -a ] || { echo "docker stub: ps without -a" >&2; exit 99; }
    [ -z "${FAKE_ALL_FAIL:-}" ] || exit 1
    printf '%s\n' "$FAKE_ALL" ;;
  # `docker exec donalabs-open-webui sh -c SCRIPT`: runs SCRIPT here (real sh,
  # real curl) with only the container env Open WebUI gets from compose, taken
  # from FAKE_OLLAMA / FAKE_OPENAI / FAKE_OPENAI_KEY. FAKE_EXEC_FAIL: the
  # container is not running. Inside, `curl` is a shim that logs its argv (what
  # the host's `ps` shows) to ../curl.argv; FAKE_NOCURL: no curl at all.
  exec)
    [ -z "${FAKE_EXEC_FAIL:-}" ] || { echo "Error response from daemon: container is not running" >&2; exit 1; }
    [ "${2:-}" = donalabs-open-webui ] && [ "${3:-}" = sh ] && [ "${4:-}" = -c ] \
      || { echo "docker stub: unexpected exec: $*" >&2; exit 99; }
    cbin="$(cd "$(dirname "$0")/.." && pwd)/cbin"
    cpath="$cbin:$PATH"
    [ -z "${FAKE_NOCURL:-}" ] || cpath="$cbin/empty"
    exec env -i PATH="$cpath" OLLAMA_BASE_URL="${FAKE_OLLAMA:-}" \
      OPENAI_API_BASE_URL="${FAKE_OPENAI:-}" OPENAI_API_KEY="${FAKE_OPENAI_KEY:-}" \
      "$(command -v sh)" -c "$5" ;;
  *) echo "docker stub: unsupported: $*" >&2; exit 1 ;;
esac
SH
  # df stub: `df -Pk -- DIR`. Each FAKE_DF* is "DEVICE SIZE_GB FREE_MB" or "FAIL".
  cat > "$SB/bin/df" <<'SH'
#!/usr/bin/env bash
case "${*: -1}" in
  "/fake/docker data") spec="$FAKE_DF" ;;
  /fake/containerd)    spec="$FAKE_DF_CTD" ;;
  *) echo "${*: -1}" >> "$(dirname "$0")/../df.backups"; spec="$FAKE_DF_BACKUPS" ;;
esac
[ "$spec" != FAIL ] || { echo "df: no such directory" >&2; exit 1; }
read -r dev size free <<< "$spec"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "$dev $(( (size * 1000000000 + 1023) / 1024 )) 1 $(( (free * 1000000 + 1023) / 1024 )) 1% /"
SH
  chmod +x "$SB/bin/df"
  export DONALABS_CONTAINERD_ROOT=/fake/containerd FAKE_ENGINE="" FAKE_INFO_FAIL="" FAKE_DRIVERS=""
  export FAKE_DF="/dev/sda1 250 120000" FAKE_DF_CTD="/dev/sda1 250 120000" FAKE_DF_BACKUPS="/dev/sda1 250 120000"
  mkdir -p "$SB/cbin/empty"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.argv"\nexec %s "$@"\n' \
    "$SB" "$(command -v curl)" > "$SB/cbin/curl"
  chmod +x "$SB/bin/docker" "$SB/cbin/curl" "$SB/scripts/health.sh"
  : > "$SB/curl.argv"
  : > "$WORK/status"
  : > "$WORK/status.log"
  export FAKE_PS="" FAKE_PS_FAIL="" FAKE_CONFIG_FAIL="" FAKE_ALL_FAIL="" FAKE_ALL="$ALL_UP"
  export FAKE_EXEC_FAIL="" FAKE_NOCURL="" FAKE_OLLAMA="" FAKE_OPENAI="" FAKE_OPENAI_KEY=""
}

run_health() {
  set +e
  OUT="$(PATH="$SB/bin:$PATH" "$SB/scripts/health.sh" 2>&1)"
  RC=$?
  set -e
}

# Row of the endpoint table for a service, spaces squeezed: "<label> <code> <url>".
# (No colours to strip: lib.sh only colours a terminal, and OUT is captured.)
row() { grep "^$1 " <<< "$OUT" | tr -s ' ' || true; }

# --- 1. everything up --------------------------------------------------------
new_sandbox
run_health
check "all up: exit 0" [ "$RC" -eq 0 ]
check "all up: says how many were probed" grep -q 'all 6 probed services reachable' <<< "$OUT"
check "all up: vaultwarden shows 200" grep -q "^vaultwarden 200 http://127.0.0.1:$PORT/alive$" <<< "$(row vaultwarden)"

# --- 2. a service answers 503 ------------------------------------------------
new_sandbox
echo "/api/health 503" > "$WORK/status"
run_health
check "503: exit 1" [ "$RC" -eq 1 ]
check "503: the HTTP column says 503, not 503000" grep -q '^plausible 503 ' <<< "$(row plausible)"
check "503: the others still show 200" grep -q '^n8n 200 ' <<< "$(row n8n)"
check "503: does not claim success" not grep -qE 'all [0-9 ]*probed services reachable' <<< "$OUT"

# 4xx counts as down too (a 404 on the health path is not healthy).
new_sandbox
echo "/healthz 404" > "$WORK/status"
run_health
check "404: exit 1" [ "$RC" -eq 1 ]
check "404: the HTTP column says 404" grep -q '^n8n 404 ' <<< "$(row n8n)"

# 3xx counts as reachable (some apps redirect their health path).
new_sandbox
echo "/auth/login 302" > "$WORK/status"
run_health
check "302: still exit 0" [ "$RC" -eq 0 ]
check "302: the HTTP column says 302" grep -q '^calcom 302 ' <<< "$(row calcom)"

# --- 3. nothing listening ----------------------------------------------------
new_sandbox
sed -i "s/^N8N_HOST_PORT=.*/N8N_HOST_PORT=$DEAD_PORT/" "$SB/.env"
run_health
check "connection refused: exit 1" [ "$RC" -eq 1 ]
check "connection refused: the HTTP column says 000, not 000000" grep -q '^n8n 000 ' <<< "$(row n8n)"

# --- 4. a check that checked nothing never succeeds ---------------------------
new_sandbox
rm "$SB/.env"
run_health
check "no .env: exit 1" [ "$RC" -eq 1 ]
check "no .env: says so" grep -q 'no .env found' <<< "$OUT"
check "no .env: does not claim success" not grep -qE 'all [0-9 ]*probed services reachable' <<< "$OUT"

# lib.sh's health_targets returns nothing (e.g. a future edit breaks it).
new_sandbox
printf '\nhealth_targets() { :; }\n' >> "$SB/scripts/lib.sh"
run_health
check "zero targets: exit 1" [ "$RC" -eq 1 ]
check "zero targets: says nothing was checked" grep -q 'no endpoint was probed' <<< "$OUT"

# health_targets fails outright.
new_sandbox
printf '\nhealth_targets() { return 3; }\n' >> "$SB/scripts/lib.sh"
run_health
check "targets fail: exit 1" [ "$RC" -eq 1 ]
check "targets fail: does not claim success" not grep -qE 'all [0-9 ]*probed services reachable' <<< "$OUT"

# --- 5. container health -----------------------------------------------------
new_sandbox
export FAKE_PS=$'donalabs-n8n running healthy\ndonalabs-plausible running unhealthy\ndonalabs-calcom running '
run_health
check "unhealthy container: exit 1 even with every endpoint up" [ "$RC" -eq 1 ]
check "unhealthy container: named" grep -q 'container not healthy: donalabs-plausible (unhealthy)' <<< "$OUT"
check "unhealthy container: healthy ones not named" not grep -q 'container not healthy: donalabs-n8n' <<< "$OUT"
check "unhealthy container: one without a healthcheck is not named" not grep -q 'container not healthy: donalabs-calcom' <<< "$OUT"

new_sandbox
export FAKE_PS='donalabs-plausible restarting '
run_health
check "restart loop: exit 1" [ "$RC" -eq 1 ]
check "restart loop: named" grep -q 'container not healthy: donalabs-plausible (restarting)' <<< "$OUT"

# Still starting (health: starting) or exited one-shot jobs are not failures.
new_sandbox
export FAKE_PS=$'donalabs-calcom running starting\ndonalabs-init exited '
run_health
check "starting / exited one-shot: exit 0" [ "$RC" -eq 0 ]

# Compose cannot list state/health: the skip is announced, endpoints still decide.
new_sandbox
export FAKE_PS_FAIL=1
run_health
check "ps --format fails, endpoints up: exit 0" [ "$RC" -eq 0 ]
check "ps --format fails: warns that container health was not checked" grep -q 'container health NOT checked' <<< "$OUT"
new_sandbox
export FAKE_PS_FAIL=1
echo "/alive 503" > "$WORK/status"
run_health
check "ps --format fails, an endpoint down: exit 1" [ "$RC" -eq 1 ]

# --- 6. Open WebUI model provider (advisory: never changes the exit status) ---
# Lines of the provider section only.
prov_out() { sed -n '/== Open WebUI model provider ==/,$p' <<< "$OUT"; }

new_sandbox
run_health
check "no provider: exit 0 (advisory)" [ "$RC" -eq 0 ]
check "no provider: says none is set" grep -q 'none set: OPENWEBUI_OLLAMA_BASE_URL and OPENWEBUI_OPENAI_API_BASE_URL' <<< "$OUT"
check "no provider: points at the admin Connections page" grep -q 'Admin Panel → Settings → Connections' <<< "$OUT"
check "no provider: still the success verdict" grep -q 'all 6 probed services reachable' <<< "$OUT"
check "no provider: exec ran nothing against the server" not grep -q '/api/tags\|/models' "$WORK/status.log"

new_sandbox
export FAKE_OLLAMA="http://127.0.0.1:$PORT/"
run_health
check "ollama up: exit 0" [ "$RC" -eq 0 ]
check "ollama up: reported with its code" grep -q "ollama: http://127.0.0.1:$PORT answered 200" <<< "$OUT"
check "ollama up: probed /api/tags (trailing / of the base URL dropped)" grep -q $'^/api/tags\t$' "$WORK/status.log"
check "ollama up: no 'none set' warning" not grep -q 'none set' <<< "$OUT"

new_sandbox
export FAKE_OLLAMA="http://127.0.0.1:$DEAD_PORT"
run_health
check "ollama down: exit still 0" [ "$RC" -eq 0 ]
check "ollama down: unreachable" grep -q "ollama: http://127.0.0.1:$DEAD_PORT unreachable from the container" <<< "$OUT"
check "ollama down (not host.docker.internal): no OLLAMA_HOST hint" not grep -q 'OLLAMA_HOST' <<< "$OUT"

# host.docker.internal does not resolve here, which curl reports like a refused
# connection (000): enough to check the host-Ollama hint.
new_sandbox
export FAKE_OLLAMA="http://host.docker.internal:$DEAD_PORT"
run_health
check "host ollama down: exit 0" [ "$RC" -eq 0 ]
check "host ollama down: suggests the Docker bridge, not only 127.0.0.1" grep -q 'OLLAMA_HOST=172.17.0.1:11434' <<< "$OUT"
check "host ollama down: warns that 0.0.0.0 exposes it" grep -q '0.0.0.0 also works but exposes Ollama' <<< "$OUT"

new_sandbox
echo "/api/tags 500" > "$WORK/status"
export FAKE_OLLAMA="http://127.0.0.1:$PORT"
run_health
check "ollama 500: exit 0" [ "$RC" -eq 0 ]
check "ollama 500: the code is shown" grep -q "ollama: http://127.0.0.1:$PORT answered 500$" <<< "$OUT"

new_sandbox
echo "auth /v1/models sk-test-GOODKEY" > "$WORK/status"
export FAKE_OPENAI="http://127.0.0.1:$PORT/v1" FAKE_OPENAI_KEY="sk-test-GOODKEY"
run_health
check "openai good key: exit 0" [ "$RC" -eq 0 ]
check "openai good key: answered 200" grep -q "openai: http://127.0.0.1:$PORT/v1 answered 200" <<< "$OUT"
check "openai: probed /v1/models with the container's key" grep -q $'^/v1/models\tBearer sk-test-GOODKEY$' "$WORK/status.log"
check "openai: the key is never printed" not grep -q 'GOODKEY' <<< "$OUT"
check "openai: curl really ran in the container" grep -q '/v1/models' "$SB/curl.argv"
check "openai: the key is in no argv (host ps shows container processes)" not grep -q 'GOODKEY' "$SB/curl.argv"

new_sandbox
echo "auth /v1/models sk-test-GOODKEY" > "$WORK/status"
export FAKE_OPENAI="http://127.0.0.1:$PORT/v1" FAKE_OPENAI_KEY="sk-test-WRONGKEY"
run_health
check "openai wrong key: exit 0" [ "$RC" -eq 0 ]
check "openai wrong key: says the key was refused" grep -q 'answered 401: the key was refused (check OPENWEBUI_OPENAI_API_KEY)' <<< "$OUT"
check "openai wrong key: the key is never printed" not grep -q 'WRONGKEY' <<< "$OUT"

# Both providers: one line each. Credentials in a URL are not printed.
new_sandbox
export FAKE_OLLAMA="http://admin:s3cretpw@127.0.0.1:$PORT" FAKE_OPENAI="http://127.0.0.1:$DEAD_PORT/v1"
run_health
check "both: ollama line" grep -q "ollama: http://127.0.0.1:$PORT answered 200" <<< "$OUT"
check "both: openai line" grep -q "openai: http://127.0.0.1:$DEAD_PORT/v1 unreachable from the container" <<< "$OUT"
check "both: user:pass@ in a URL is not printed" not grep -q 's3cretpw' <<< "$OUT"

# The container cannot run commands: said so, never silently skipped.
new_sandbox
export FAKE_EXEC_FAIL=1
run_health
check "exec fails: exit 0 when the endpoints are up" [ "$RC" -eq 0 ]
check "exec fails: says the provider was not checked" grep -q 'not checked: cannot run a command in donalabs-open-webui' <<< "$OUT"
check "exec fails: no 'none set' claim" not grep -q 'none set' <<< "$OUT"
new_sandbox
export FAKE_EXEC_FAIL=1
echo "/alive 503" > "$WORK/status"
run_health
check "exec fails, an endpoint down: still exit 1" [ "$RC" -eq 1 ]

# No curl in the container: said so, never "unreachable" (nor a URL lost).
new_sandbox
export FAKE_NOCURL=1 FAKE_OLLAMA="http://127.0.0.1:$PORT"
run_health
check "no curl: exit 0" [ "$RC" -eq 0 ]
check "no curl: says the provider was not checked" grep -q 'not checked: curl is not available in donalabs-open-webui' <<< "$OUT"
check "no curl: no unreachable claim" not grep -q 'unreachable' <<< "$OUT"
new_sandbox
export FAKE_NOCURL=1
run_health
check "no curl, no provider: still 'none set'" grep -q 'none set' <<< "$OUT"

# The verdict stays the last line: the provider section comes before it.
new_sandbox
export FAKE_OLLAMA="http://127.0.0.1:$DEAD_PORT"
run_health
check "provider section precedes the verdict" grep -q 'all 6 probed services reachable' <<< "$(prov_out | tail -n 1)"

# --- 7. containers that are down but have no endpoint of their own -------------
new_sandbox
run_health
check "all containers up: exit 0" [ "$RC" -eq 0 ]
check "all containers up: nothing reported" not grep -qE 'container not running|NOT checked' <<< "$OUT"

new_sandbox
export FAKE_ALL="${ALL_UP/donalabs-cache|running|Up 2 hours (healthy)/donalabs-cache|exited|Exited (137) 3 minutes ago}"
run_health
check "stopped container: exit 1 even with every endpoint up" [ "$RC" -eq 1 ]
check "stopped container: named with its status" grep -qF 'container not running: donalabs-cache (Exited (137) 3 minutes ago)' <<< "$OUT"
check "stopped container: only that one" [ "$(grep -c 'container not running' <<< "$OUT")" -eq 1 ]
check "stopped container: does not claim success" not grep -qE 'all [0-9 ]*probed services reachable' <<< "$OUT"

# Missing altogether; a longer name that contains it is not a match.
new_sandbox
export FAKE_ALL=$'old-donalabs-app|running|Up 1 hour\ndonalabs-app-2|running|Up 1 hour\n'"${ALL_UP#*$'\n'}"
run_health
check "missing container: exit 1" [ "$RC" -eq 1 ]
check "missing container: named" grep -qF 'container not running: donalabs-app (no such container)' <<< "$OUT"

new_sandbox
export FAKE_ALL="${ALL_UP%$'\n'*}"
run_health
check "service without container_name: looked up as <project>-<service>-1" \
  grep -qF 'container not running: donalabs-unnamed-1 (no such container)' <<< "$OUT"

new_sandbox
export FAKE_ALL="${ALL_UP/donalabs-app|running|Up 2 hours/donalabs-app|paused|Up 2 hours (Paused)}"
run_health
check "paused container: exit 1" [ "$RC" -eq 1 ]

# A one-shot job (restart "no" or no policy) may be finished or never created.
new_sandbox
export FAKE_ALL="$ALL_UP"$'\ndonalabs-init|exited|Exited (0) 2 hours ago'
run_health
check "finished one-shot / no restart policy: exit 0" [ "$RC" -eq 0 ]

# A restart loop is reported once, not by both checks.
new_sandbox
export FAKE_PS='donalabs-app restarting '
export FAKE_ALL="${ALL_UP/donalabs-app|running|Up 2 hours/donalabs-app|restarting|Restarting (1) 5 seconds ago}"
run_health
check "restart loop: reported once" [ "$(grep -c '✗.*donalabs-app' <<< "$OUT")" -eq 1 ]
check "restart loop: exit 1" [ "$RC" -eq 1 ]
# ...and still seen when Compose does not list it (another project).
export FAKE_PS=""
run_health
check "restart loop in another Compose project: exit 1" [ "$RC" -eq 1 ]

# Same for unhealthy: a running container of another project, or of this one.
new_sandbox
export FAKE_ALL="${ALL_UP/(healthy)/(unhealthy)}"
run_health
check "unhealthy in another Compose project: exit 1" [ "$RC" -eq 1 ]
check "unhealthy in another Compose project: named" grep -qF 'container not healthy: donalabs-cache (unhealthy)' <<< "$OUT"
export FAKE_PS='donalabs-cache running unhealthy'
run_health
check "unhealthy: reported once" [ "$(grep -c '✗.*donalabs-cache' <<< "$OUT")" -eq 1 ]

# Cannot tell what should be running: announced, endpoints still decide.
for how in FAKE_CONFIG_FAIL FAKE_ALL_FAIL; do
  new_sandbox
  export "$how=1"
  run_health
  check "$how: exit 0 when the endpoints are up" [ "$RC" -eq 0 ]
  check "$how: warns that stopped ones were not checked" grep -q 'stopped or missing ones NOT checked' <<< "$OUT"
done
new_sandbox
: > "$SB/config.yml"
run_health
check "empty config: warns instead of passing silently" grep -q 'stopped or missing ones NOT checked' <<< "$OUT"

# The real compose files, resolved by the real Compose: exactly the services
# with an always-on policy, by container name, and never the yt-dlp tool.
if docker compose version >/dev/null 2>&1; then
  R="$WORK/repo"; mkdir -p "$R"
  cp -R "$REPO/scripts" "$REPO/services" "$REPO/docker-compose.yml" "$REPO/.env.example" "$R/"
  "$R/scripts/generate-secrets.sh" >/dev/null 2>&1
  got="$(bash -c '. "$1/scripts/lib.sh"; always_on_containers' _ "$R" | sort)"
  # Left out: yt-dlp (a tool) and the optional task router (`--profile router`).
  base="$(grep -hE '^    container_name:' "$REPO"/services/*/docker-compose.yml | awk '{print $2}' \
    | grep -vxE 'donalabs-(ytdlp|router-ollama|task-router)' | sort)"
  check "real compose config: every service container is expected, optional ones are not" [ "$got" = "$base" ]
  # With the profile on, its model server must be up; the router itself is a one-shot job.
  got="$(COMPOSE_PROFILES=router bash -c '. "$1/scripts/lib.sh"; always_on_containers' _ "$R" | sort)"
  want="$(printf '%s\n' "$base" donalabs-router-ollama | sort)"
  check "real compose config: the router profile adds its model server" [ "$got" = "$want" ]
  check "real compose config: includes Penpot's exporter" grep -qx donalabs-penpot-exporter <<< "$got"
elif [ "${CI:-}" = "true" ]; then
  fail "docker compose is required in CI to check the real compose files"
else
  echo "  skip  docker compose not found: real compose files not checked"
fi

# --- 7b. *_HOST_PORT: probes go to the port Compose publishes on --------------
# Compose resolves ${N8N_HOST_PORT:-5678} from the shell first, then from .env.
# After `N8N_HOST_PORT=5679 ./start.sh` the service is on 5679, whatever .env
# says: probing .env's port there reported a healthy stack as down (exit 1).
new_sandbox
sed -i "s/^N8N_HOST_PORT=.*/N8N_HOST_PORT=$DEAD_PORT/" "$SB/.env"
export N8N_HOST_PORT="$PORT"
run_health
check "a port in the shell wins over .env: exit 0" [ "$RC" -eq 0 ]
check "a port in the shell wins over .env: probed there" grep -q "^n8n 200 http://127.0.0.1:$PORT/healthz$" <<< "$(row n8n)"
new_sandbox
export N8N_HOST_PORT="$DEAD_PORT"
run_health
check "a port in the shell with nothing on it: exit 1" [ "$RC" -eq 1 ]
check "  that service is the one reported down" grep -q "^n8n 000 http://127.0.0.1:$DEAD_PORT/healthz$" <<< "$(row n8n)"
check "  the other five still answer" [ "$(grep -cE "^[a-z-]+ +200 +http://127.0.0.1:$PORT/" <<< "$OUT")" -eq 5 ]
unset N8N_HOST_PORT

# target_port LABEL LINE: the port of that service's probe with LINE in .env.
target_port() {
  printf '%s\n' "$2" > "$SB/.env"
  bash -c '. "$1/scripts/lib.sh"; health_targets' _ "$SB" | sed -n -E "s#^$1\\|http://[^/]*:([0-9]+)/.*#\\1#p"
}
new_sandbox
check "no VW_HOST_PORT in .env: the default port"   [ "$(target_port vaultwarden "TZ=UTC")" = 8200 ]
check "VW_HOST_PORT= in .env: the default port"     [ "$(target_port vaultwarden "VW_HOST_PORT=")" = 8200 ]
check "a quoted, commented, CRLF port in .env"      [ "$(target_port vaultwarden $'export VW_HOST_PORT="8300" # vault\r')" = 8300 ]
check "a port in the shell wins over the one in .env" \
  [ "$(VW_HOST_PORT=8400 target_port vaultwarden "VW_HOST_PORT=8300")" = 8400 ]
check "an empty port in the shell means the default, as in Compose" \
  [ "$(VW_HOST_PORT="" target_port vaultwarden "VW_HOST_PORT=8300")" = 8200 ]
check "a port in the shell moves only its own service" \
  [ "$(VW_HOST_PORT=8400 target_port n8n "N8N_HOST_PORT=5700")" = 5700 ]

# The same against the real Compose and the real compose files: whatever sets a
# port, health.sh probes exactly the ports Compose publishes.
if [ -e "${R:-}/docker-compose.yml" ]; then
  compose_ports() { ( cd "$R" && docker compose config ) | sed -n 's/^ *published: *//p' | tr -d "\"'" | sort; }
  probe_ports() { bash -c '. "$1/scripts/lib.sh"; health_targets' _ "$R" | sed -E 's#.*:([0-9]+)/.*#\1#' | sort; }
  same_ports() { local want; want="$(compose_ports)"; [ "$(wc -l <<< "$want")" -eq 6 ] && [ "$want" = "$(probe_ports)" ]; }
  check "real compose: probes the six published ports (.env alone)" same_ports
  export N8N_HOST_PORT=5999
  check "real compose: follows a port set in the shell" same_ports
  check "real compose: ...which is the one Compose publishes" grep -qx 5999 <<< "$(compose_ports)"
  unset N8N_HOST_PORT
  sed -i 's/^VW_HOST_PORT=.*/VW_HOST_PORT=8300/' "$R/.env"
  check "real compose: follows a port changed in .env" same_ports
  export VW_HOST_PORT=""
  check "real compose: an empty port in the shell is the default there too" same_ports
  check "real compose: ...so not .env's 8300" not grep -qx 8300 <<< "$(compose_ports)"
  unset VW_HOST_PORT
  sed -i 's/^VW_HOST_PORT=.*/VW_HOST_PORT=8200/' "$R/.env"
fi

# --- 8. BIND_ADDR: probes go to the address the ports are published on ----------
# Docker publishes on BIND_ADDR only, so with a LAN address nothing answers on
# 127.0.0.1. 127.0.0.2 plays that address: a second server listens only there.
python3 -I "$WORK/server.py" "$WORK/status" "$WORK/port2" 127.0.0.2 &
SERVER2_PID=$!
for _ in $(seq 1 100); do [ -s "$WORK/port2" ] && break; sleep 0.05; done
if [ -s "$WORK/port2" ]; then
  PORT2="$(cat "$WORK/port2")"
  : > "$WORK/status"
  new_sandbox
  sed -i "s/=$PORT\$/=$PORT2/" "$SB/.env"
  run_health
  check "control: ports published elsewhere are down on 127.0.0.1" [ "$RC" -eq 1 ]
  echo "BIND_ADDR=127.0.0.2" >> "$SB/.env"
  run_health
  check "specific BIND_ADDR: exit 0" [ "$RC" -eq 0 ]
  check "specific BIND_ADDR: all six probed there" [ "$(grep -c "200 .*http://127.0.0.2:$PORT2/" <<< "$OUT")" -eq 6 ]
  export http_proxy="http://127.0.0.1:$DEAD_PORT" no_proxy=localhost,127.0.0.1
  run_health
  check "specific BIND_ADDR: an http_proxy is not used" [ "$RC" -eq 0 ]
  unset http_proxy no_proxy
else
  fail "second local HTTP server (127.0.0.2) did not start"
fi

new_sandbox
echo "BIND_ADDR=0.0.0.0" >> "$SB/.env"
run_health
check "BIND_ADDR=0.0.0.0: probed on 127.0.0.1, exit 0" [ "$RC" -eq 0 ]

# target_host LINE: the host of every probe with LINE in .env (one if they agree).
target_host() {
  printf '%s\n' "$1" > "$SB/.env"
  bash -c '. "$1/scripts/lib.sh"; health_targets' _ "$SB" | sed -E 's#^[^|]*\|http://(.*):[0-9]+/.*#\1#' | sort -u
}
while IFS='>' read -r line want; do
  check "'$line' is probed at $want" [ "$(target_host "$line")" = "$want" ]
done <<'EOF'
>127.0.0.1
BIND_ADDR=>127.0.0.1
BIND_ADDR=0.0.0.0>127.0.0.1
BIND_ADDR="192.168.1.20" # LAN>192.168.1.20
BIND_ADDR=[::]>[::1]
BIND_ADDR=::>[::1]
BIND_ADDR=[::1]>[::1]
BIND_ADDR=fd00::5>[fd00::5]
EOF
check "a BIND_ADDR in the shell wins over .env" \
  [ "$(BIND_ADDR=192.168.1.20 target_host BIND_ADDR=127.0.0.1)" = 192.168.1.20 ]

# --- 9. disk space -------------------------------------------------------------
# disk_out: the lines of the disk section only.
disk_out() { sed -n '/== Disk space ==/,/== Open WebUI/p' <<< "$OUT"; }
SNAP="io.containerd.snapshotter.v1"

new_sandbox
run_health
check "disk fine: exit 0" [ "$RC" -eq 0 ]
check "disk fine: free space shown, path with a space whole" \
  grep -qF '✓ disk for Docker data (/fake/docker data): 120.0 GB free of 250 GB' <<< "$OUT"
check "disk fine: one filesystem, one line" [ "$(grep -c 'disk for' <<< "$OUT")" -eq 1 ]
check "disk fine: no cleanup advice" not grep -q 'docker system df' <<< "$OUT"

# FREE_MB -> exit status and mark, on both sides of each threshold.
while read -r free want mark; do
  new_sandbox
  export FAKE_DF="/dev/sda1 250 $free" FAKE_DF_BACKUPS="/dev/sda1 250 $free"
  run_health
  check "$free MB free: exit $want" [ "$RC" -eq "$want" ]
  check "$free MB free: marked $mark" grep -q "^$mark disk for Docker data" <<< "$OUT"
done <<'EOF'
10000 0 ✓
9990 0 !
2000 0 !
1990 1 ✗
0 1 ✗
EOF

new_sandbox
export FAKE_DF="/dev/sda1 250 1800"
run_health
check "almost full: says how much is left" grep -q '1.8 GB free of 250 GB: almost full' <<< "$OUT"
check "almost full: says how to look" grep -q 'docker system df' <<< "$OUT"
check "almost full: the verdict blames the disk, not the services" \
  grep -q 'services up, but the disk is almost full' <<< "$(tail -n 1 <<< "$OUT")"
check "almost full: does not claim success" not grep -qE 'all [0-9 ]*probed services reachable' <<< "$OUT"
echo "/alive 503" > "$WORK/status"
run_health
check "almost full and a service down: the verdict names the services" \
  grep -q 'services not healthy' <<< "$(tail -n 1 <<< "$OUT")"

# Images on a filesystem of their own (containerd image store).
new_sandbox
export FAKE_DRIVERS="$SNAP" FAKE_DF_CTD="/dev/sdb1 100 1000"
run_health
check "containerd disk almost full: exit 1" [ "$RC" -eq 1 ]
check "containerd disk almost full: named" grep -qF '✗ disk for images (/fake/containerd)' <<< "$OUT"
export FAKE_DRIVERS=""
run_health
check "containerd disk of an engine that does not use it: ignored" [ "$RC" -eq 0 ]

# backups/ on another disk: warned about, never a failure of the stack.
new_sandbox
mkdir "$SB/backups"
export FAKE_DF_BACKUPS="/dev/sdc1 500 500"
run_health
check "backups disk full: exit 0" [ "$RC" -eq 0 ]
check "backups disk full: warned" grep -qF "! disk for backups ($SB/backups): 0.5 GB free" <<< "$OUT"
new_sandbox
run_health
check "no backups/ yet: the repo's own disk is measured" [ "$(cat "$SB/df.backups")" = "$SB" ]
export FAKE_DF_BACKUPS=FAIL
run_health
check "backups disk unreadable: exit 0" [ "$RC" -eq 0 ]
check "backups disk unreadable: said" grep -q 'disk for backups not checked' <<< "$OUT"

# Cannot be measured: said, never a failure and never a silent pass.
for how in "FAKE_ENGINE=docker-desktop" "FAKE_INFO_FAIL=1" "FAKE_DF=FAIL"; do
  new_sandbox
  export "${how?}"
  run_health
  check "$how: exit 0 when the endpoints are up" [ "$RC" -eq 0 ]
  check "$how: says Docker's disk was not checked" grep -q "Docker's disk not checked" <<< "$(disk_out)"
  check "$how: no claim about it" not grep -q 'disk for Docker data' <<< "$OUT"
done

echo "health.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
