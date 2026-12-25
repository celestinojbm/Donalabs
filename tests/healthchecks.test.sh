#!/usr/bin/env bash
# Every always-on container must have a healthcheck. Without one, Docker shows a
# hung process as plain "Up", and scripts/health.sh cannot tell it from a
# working one unless it has a published endpoint of its own.
#
#   * the real compose files (root + proxy), resolved by the real `docker compose
#     config` (client side, no daemon): each service with an always-on restart
#     policy has an enabled healthcheck. Services behind a profile (yt-dlp) are
#     not part of the default stack and are not checked, as in health.sh;
#   * the checker itself catches a missing, disabled or NONE healthcheck;
#   * the Penpot and Plausible probes, taken from the compose files and run
#     against a local server: they pass on a good answer and fail when the
#     server errors, hangs or is down. Whether the images ship curl/wget and
#     answer on those paths cannot be tested here (nothing is pulled).
#
# Needs docker compose, python3, curl and wget: a failure if missing in CI, a
# skip elsewhere.
#
#   bash tests/healthchecks.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "healthchecks"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
fails() { ! "$@"; }

missing=""
docker compose version >/dev/null 2>&1 || missing="docker compose"
for t in python3 curl wget; do command -v "$t" >/dev/null 2>&1 || missing="${missing:+$missing, }$t"; done
if [ -n "$missing" ]; then
  if [ "${CI:-}" = "true" ]; then
    fail "required in CI, not found: $missing"
    echo "  $PASS passed, $FAIL failed"; exit 1
  fi
  echo "  skip  not found: $missing"
  exit 0
fi

WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() { [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

# unchecked < config.json: always-on services without a working healthcheck.
# Exits 2 if there is no always-on service at all: nothing would be checked.
cat > "$WORK/unchecked.py" <<'PY'
import json, sys
always_on = 0
for name, s in sorted(json.load(sys.stdin)["services"].items()):
    if s.get("restart") not in ("always", "unless-stopped"):
        continue
    always_on += 1
    hc = s.get("healthcheck") or {}
    test = hc.get("test") or []
    if hc.get("disable") or not test or test[0] == "NONE":
        print(name)
sys.exit(0 if always_on else 2)
PY
unchecked() { python3 -I "$WORK/unchecked.py"; }

# --- the checker catches what it should ---------------------------------------
planted() { # HEALTHCHECK_YAML: resolve a one-service file and run the checker
  printf 'services:\n  app:\n    image: x\n    restart: unless-stopped\n%s' "$1" > "$WORK/planted.yml"
  docker compose -f "$WORK/planted.yml" config --format json | unchecked
}
check "catches a missing healthcheck"  [ "$(planted '')" = app ]
check "catches a disabled healthcheck" [ "$(planted $'    healthcheck:\n      disable: true\n')" = app ]
check "catches test: NONE"             [ "$(planted $'    healthcheck:\n      test: ["NONE"]\n')" = app ]
check "accepts a real healthcheck"     [ -z "$(planted $'    healthcheck:\n      test: ["CMD", "true"]\n')" ]
none_rc=0; unchecked <<< '{"services":{"job":{"image":"x"}}}' || none_rc=$?
check "a stack with nothing always-on is an error, not a pass" [ "$none_rc" -eq 2 ]

# --- the real compose files ---------------------------------------------------
R="$WORK/repo"; mkdir -p "$R"
cp -R "$REPO/scripts" "$REPO/services" "$REPO/proxy" "$REPO/docker-compose.yml" "$REPO/.env.example" "$R/"
"$R/scripts/generate-secrets.sh" >/dev/null 2>&1
for f in docker-compose.yml proxy/docker-compose.yml; do
  if docker compose -f "$R/$f" --env-file "$R/.env" config --format json > "$WORK/config.json" 2>"$WORK/err" \
     && bad="$(unchecked < "$WORK/config.json")"; then
    if [ -z "$bad" ]; then pass "$f: every always-on service has a healthcheck"
    else fail "$f: always-on services without a healthcheck:" "$(tr '\n' ' ' <<< "$bad")"; fi
  else
    fail "$f: could not be checked" "$(head -c 300 "$WORK/err")"
  fi
done

# --- the probes themselves ----------------------------------------------------
# ok: only the given path answers 200, the rest 404. error: 500. hang: accepts
# the connection and never answers, like a frozen process.
cat > "$WORK/server.py" <<'PY'
import http.server, sys, time
mode_file, port_file = sys.argv[1:]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        mode, path = open(mode_file).read().split()
        if mode == "hang":
            time.sleep(30)
            return
        self.send_response(500 if mode == "error" else 200 if self.path == path else 404)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
s.daemon_threads = True
open(port_file, "w").write(str(s.server_port))
s.serve_forever()
PY
echo "ok /" > "$WORK/mode"
python3 -I "$WORK/server.py" "$WORK/mode" "$WORK/port" &
SERVER_PID=$!
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port")"
DEAD_PORT="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

docker compose -f "$R/docker-compose.yml" --env-file "$R/.env" config --format json > "$WORK/config.json"

# probe SERVICE CONTAINER_PORT PORT: run the service's own healthcheck command
# with its port replaced by a local one. 97 = not the command/port expected.
probe() {
  local svc="$1" cport="$2" port="$3" out
  out="$(python3 -I - "$WORK/config.json" "$svc" <<'PY'
import json, sys
t = json.load(open(sys.argv[1]))["services"][sys.argv[2]].get("healthcheck", {}).get("test", [])
if t[:1] == ["CMD"]: print("\n".join(t[1:]))
PY
)"
  local -a cmd; mapfile -t cmd <<< "$out"
  [[ "$out" == *"http://127.0.0.1:${cport}/"* ]] || return 97
  cmd=("${cmd[@]/127.0.0.1:${cport}/127.0.0.1:${port}}")
  # GNU wget retries after a timeout, the image's busybox wget does not.
  [ "${cmd[0]}" != wget ] || cmd=(wget -t 1 "${cmd[@]:1}")
  # `timeout` is Docker's own limit for the probe (timeout: 10s).
  env -u http_proxy -u HTTP_PROXY -u all_proxy -u ALL_PROXY timeout 10 "${cmd[@]}" >/dev/null 2>&1
}

while read -r svc cport path; do
  echo "ok $path" > "$WORK/mode"
  check "$svc: passes when $path answers 200" probe "$svc" "$cport" "$PORT"
  check "$svc: fails when nothing listens" fails probe "$svc" "$cport" "$DEAD_PORT"
  echo "ok /elsewhere" > "$WORK/mode"
  if [ "$svc" = penpot-mcp ]; then
    # No health endpoint upstream: its real answer on / is a 404.
    check "$svc: passes on a 404 (the server answers)" probe "$svc" "$cport" "$PORT"
  else
    check "$svc: fails on any other path (404)" fails probe "$svc" "$cport" "$PORT"
    echo "error /" > "$WORK/mode"
    check "$svc: fails on a 500" fails probe "$svc" "$cport" "$PORT"
  fi
done <<'EOF'
penpot-frontend 8080 /
penpot-backend 6060 /readyz
penpot-exporter 6061 /readyz
penpot-mcp 4401 /
plausible 8000 /api/health
EOF

# A hung server, all probes at once (each waits for its own timeout). They must
# give up by themselves (curl 28, wget 4), not be killed by `timeout` (124).
echo "hang /" > "$WORK/mode"
hung=(penpot-frontend:8080 penpot-backend:6060 penpot-exporter:6061 penpot-mcp:4401 plausible:8000)
for h in "${hung[@]}"; do
  { rc=0; probe "${h%:*}" "${h#*:}" "$PORT" || rc=$?; echo "$rc" > "$WORK/rc.${h%:*}"; } &
done
for h in "${hung[@]}"; do
  for _ in $(seq 150); do [ -s "$WORK/rc.${h%:*}" ] && break; sleep 0.1; done
  rc="$(cat "$WORK/rc.${h%:*}" 2>/dev/null || echo none)"
  case "$rc" in
    28|4) pass "${h%:*}: fails by itself when the server hangs" ;;
    *)    fail "${h%:*}: hung server: expected its own timeout, got exit $rc" ;;
  esac
done

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
