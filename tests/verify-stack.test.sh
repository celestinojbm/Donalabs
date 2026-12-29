#!/usr/bin/env bash
# Tests for scripts/verify-stack.sh: which live setups it accepts and which it
# reports, and above all its exit status.
#
#   * Section 1 reads the repo's real compose files with the real
#     `docker compose config` (client side, no daemon), so a parser that misses
#     a network or a volume, or a new service nobody probes, fails here.
#   * The rest runs the script against a docker stub local to this test that
#     serves a small declared stack and a live state each case then breaks.
#   * The probe that runs inside n8n is executed with the real node if there is
#     one (always in CI: the GitHub runners ship it).
#
#   bash tests/verify-stack.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SCRIPT="$REPO/scripts/verify-stack.sh"

echo "verify-stack.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2 | got: $3"; fi; }
# need TOOL...: 0 if all there; otherwise skip locally, fail in CI.
need() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 && continue
    if [ "${CI:-}" = true ]; then fail "$t is required in CI"; else echo "  skip  $t not found"; fi
    return 1
  done
}

WORK="$(mktemp -d)"
SERVER_PID=""
trap '[ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT

# --- 1. what it reads from the real compose files ----------------------------
if need docker jq; then
  mkdir -p "$WORK/repo"
  cp -R "$REPO/services" "$REPO/docker-compose.yml" "$WORK/repo/"
  sed 's/GENERATE/x/' "$REPO/.env.example" > "$WORK/repo/.env"
  dc() { ( cd "$WORK/repo" && docker compose "$@" ); }
  eval "$(sed -n '/^declared_stack() {/,/^}/p' "$SCRIPT")"
  got="$(declared_stack | sort)"
  # The same facts, computed by jq from Compose's JSON output.
  want="$(dc config --format json | jq -r '
    . as $c
    | (.services[] | select(.restart == "always" or .restart == "unless-stopped") | . as $s
       | "container \(.container_name)",
         (.networks | keys[] | "net \($s.container_name) \($c.networks[.].name)"),
         (.volumes // [] | .[] | select(.type == "volume")
          | "vol \($s.container_name) \($c.volumes[.source].name) \(.target)")),
      ([.services[] | select(.restart == "always" or .restart == "unless-stopped") | .networks | keys[]]
       | unique[] | $c.networks[.] | "\(if .external then "shared" else "private" end) \(.name)")' | sort)"
  if [ -n "$want" ] && [ "$want" = "$got" ]; then
    pass "reads every container, network and volume of the real stack ($(wc -l <<< "$got") facts)"
  else
    fail "reads every container, network and volume of the real stack" "$(diff <(echo "$want") <(echo "$got") || true)"
  fi
  # Every app on the shared network is probed by name, except n8n (the prober).
  apps="$(dc config --format json | jq -r '.services | to_entries[]
    | select(.value.networks | has("edge")) | .key | select(. != "n8n")' | sort)"
  peers="$(sed -n '/^PEERS=(/,/^)/s#.*"http://\([^:]*\):.*#\1#p' "$SCRIPT" | sort)"
  eq "probes every service on the shared network" "$apps" "$peers"
fi

# --- stub --------------------------------------------------------------------
# Live state in $SB: c/NAME (inspect output), n/NETWORK (members), answers
# (what node prints; missing = docker exec fails). config.yml = declared stack.
export SB="$WORK/sb"
new_sandbox() {
  rm -rf "$SB"; mkdir -p "$SB/scripts" "$SB/bin" "$SB/c" "$SB/n"
  cp "$SCRIPT" "$REPO/scripts/lib.sh" "$SB/scripts/"
  echo "TZ=UTC" > "$SB/.env"
  cat > "$SB/config.yml" <<'YML'
name: donalabs
services:
  app:
    container_name: donalabs-n8n
    environment:
      networks: decoy
      SECRET: s3cret-value
    networks:
      edge: null
      app_internal:
        aliases:
          - decoy
    restart: unless-stopped
    volumes:
      - type: volume
        source: app_data
        target: /data
        volume: {}
      - type: bind
        source: /host/file
        target: /etc/file
  db:
    networks:
      app_internal: null
    restart: always
    volumes:
      - type: volume
        source: db_data
        target: /var/lib/db
  oneshot:
    container_name: donalabs-oneshot
    networks:
      default: null
    restart: "no"
networks:
  default:
    name: donalabs_default
  app_internal:
    name: donalabs_app_internal
  edge:
    name: custom_edge
    external: true
volumes:
  app_data:
    name: donalabs_app_data
  db_data:
    name: donalabs_db_data
YML
  printf '%s\n' "state running" "net custom_edge" "net donalabs_app_internal" \
    "vol donalabs_app_data /data" > "$SB/c/donalabs-n8n"
  printf '%s\n' "state running" "net donalabs_app_internal" \
    "vol donalabs_db_data /var/lib/db" > "$SB/c/donalabs-db-1"
  printf '%s\n' donalabs-n8n "" > "$SB/n/custom_edge"
  printf '%s\n' donalabs-n8n donalabs-db-1 "" > "$SB/n/donalabs_app_internal"
  cat > "$SB/answers" <<'TXT'
200 http://vaultwarden:80/alive
307 http://calcom:3000/auth/login
200 http://plausible:8000/api/health
200 http://penpot-frontend:8080/readyz
200 http://open-webui:8080/health
TXT
  cat > "$SB/bin/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${*//$'\n'/ }" >> "$SB/calls"
last="${!#}"
case "$1 ${2:-}" in
  "info "|"compose version") ;;
  "compose config") cat "$SB/config.yml" ;;
  "inspect --type") cat "$SB/c/$last" 2>/dev/null ;;
  "network inspect") cat "$SB/n/$last" 2>/dev/null ;;
  "exec donalabs-n8n") cat "$SB/answers" 2>/dev/null ;;
  "stats --no-stream") echo "NAME CPU MEM"; [ ! -e "$SB/nostats" ] ;;
  *) echo "stub: unexpected docker $*" >&2; exit 99 ;;
esac
SH
  chmod +x "$SB/bin/docker"
}
run() {
  RC=0
  OUT="$(PATH="$SB/bin:$PATH" "$SB/scripts/verify-stack.sh" "$@" 2>&1)" || RC=$?
}
# expect NAME RC [TEXT]: exit status, and TEXT somewhere in the output.
expect() {
  if [ "$RC" -eq "$2" ] && [[ "$OUT" == *"${3:-}"* ]]; then pass "$1"
  else fail "$1" "wanted exit $2 and '${3:-}'; got exit $RC: $OUT"; fi
}

# --- 2. a stack as declared --------------------------------------------------
new_sandbox; run
expect "a stack as declared passes" 0 "matches its compose definition"
if grep -vE '^(info|compose version|compose config|inspect|network inspect|exec donalabs-n8n node|stats)( |$)' "$SB/calls"; then
  fail "only runs read-only docker commands"
else pass "only runs read-only docker commands"; fi
if [[ "$OUT" == *s3cret-value* || "$OUT" == *oneshot* ]]; then fail "prints no secret, ignores one-shot jobs" "$OUT"
else pass "prints no secret, ignores one-shot jobs"; fi

echo "other-project" >> "$SB/n/custom_edge"; run
expect "another project on the shared network is listed, not a failure" 0 "also other-project"

: > "$SB/nostats"; run
expect "docker stats failing only warns" 0 "docker stats failed"

# With COMPOSE_PROFILES=tools the config also declares yt-dlp's own network, which
# normally does not exist and has no database on it.
if [[ "$OUT" != *donalabs_default* ]]; then pass "ignores a network only a one-shot job uses"
else fail "ignores a network only a one-shot job uses" "$OUT"; fi

# --- 3. each mismatch fails --------------------------------------------------
new_sandbox; echo "net custom_edge" >> "$SB/c/donalabs-db-1"; run
expect "a database on the shared network" 1 "donalabs-db-1: on a network it should not be on: custom_edge"

new_sandbox; sed -i '/custom_edge/d' "$SB/c/donalabs-n8n"; run
expect "an app missing from the shared network" 1 "donalabs-n8n: not on its network custom_edge"

new_sandbox; echo "intruder" >> "$SB/n/donalabs_app_internal"; run
expect "an outside container on a private network" 1 "can reach its databases: intruder"

new_sandbox; sed -i 's/donalabs_db_data/0a1b2c/' "$SB/c/donalabs-db-1"; run
expect "another volume at the data path" 1 "volume donalabs_db_data not mounted at /var/lib/db (0a1b2c is there)"

new_sandbox; sed -i '/^vol/d' "$SB/c/donalabs-db-1"; run
expect "no volume at the data path" 1 "(no volume is there)"

new_sandbox; sed -i 's/running/exited/' "$SB/c/donalabs-db-1"; run
expect "a stopped container" 1 "donalabs-db-1: not running (exited)"

new_sandbox; rm "$SB/c/donalabs-db-1"; run
expect "a missing container" 1 "donalabs-db-1: no such container"

new_sandbox; rm "$SB/n/donalabs_app_internal"; run
expect "a missing network" 1 "network donalabs_app_internal does not exist"

new_sandbox; sed -i 's/^200 \(.*vaultwarden\)/ENOTFOUND \1/' "$SB/answers"; run
expect "a name that does not resolve" 1 "http://vaultwarden:80/alive: the name does not resolve"

new_sandbox; sed -i 's/^307/502/' "$SB/answers"; run
expect "a service answering 502" 1 "http://calcom:3000/auth/login: 502"

new_sandbox; sed -i 's/^200 \(.*open-webui\)/ECONNREFUSED \1/' "$SB/answers"; run
expect "a service refusing the connection" 1 "http://open-webui:8080/health: ECONNREFUSED (still starting?"

# --- 4. what could not be checked is never a success -------------------------
new_sandbox; sed -i '/plausible/d' "$SB/answers"; run
expect "a service with no result" 1 "http://plausible:8000/api/health: no result"

new_sandbox; rm "$SB/answers"; run
expect "n8n cannot run the probe" 1 "not checked: cannot run node"

new_sandbox; : > "$SB/config.yml"; run
expect "compose config yields nothing" 1 "nothing was checked"

new_sandbox; run --fix
expect "an unknown argument is a usage error" 2 "unknown argument"
if [ ! -e "$SB/calls" ]; then pass "  and docker is not called"; else fail "  and docker is not called"; fi

# --- 5. the probe itself, with a real node -----------------------------------
if need node; then
  js="$(sed -n "/^PROBE_JS='/,/'\$/p" "$SCRIPT" | sed "1s/^PROBE_JS='//; \$s/'\$//")"
  node -e '
    const s = require("http").createServer((q, r) => {
      if (q.url === "/redir") { r.writeHead(307, { location: "/500" }); return r.end(); }
      r.writeHead(+q.url.slice(1)); r.end();
    }).listen(0, "127.0.0.1", () => console.log(s.address().port));' > "$WORK/port" &
  SERVER_PID=$!
  for _ in $(seq 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
  b="http://127.0.0.1:$(cat "$WORK/port")"
  # A port nothing listens on: bound, then released. Not a fixed low one such as
  # 1: fetch refuses those itself ("bad port") without ever connecting.
  dead="http://127.0.0.1:$(node -e '
    const s = require("net").createServer().listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); });')/x"
  out="$(node -e "$js" "$b/200" "$b/redir" "$b/503" "http://no-such-host.invalid/" 2>&1)"
  eq "probe: 200, a redirect's own code and 503" "200 $b/200|307 $b/redir|503 $b/503" "$(head -3 <<< "$out" | paste -sd '|' -)"
  if grep -qE '^(ENOTFOUND|EAI_AGAIN) http://no-such-host' <<< "$out"; then pass "probe: a name that does not resolve"
  else fail "probe: a name that does not resolve" "$out"; fi
  # The exact word the script's `case` tells "still starting?" by.
  eq "probe: a refused connection is ECONNREFUSED, not a code" "ECONNREFUSED $dead" "$(node -e "$js" "$dead" 2>&1)"
  out="$(node -e "$js" "http://127.0.0.1:1/x" 2>&1)"
  if [[ "$out" =~ ^[A-Za-z_]+\ http://127\.0\.0\.1:1/x$ ]]; then pass "probe: a port fetch will not use is an error, not a code"
  else fail "probe: a port fetch will not use is an error, not a code" "$out"; fi
fi

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
