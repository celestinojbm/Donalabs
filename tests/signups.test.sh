#!/usr/bin/env bash
# Tests for scripts/signups.sh: which values count as closed for each service,
# that lock/unlock rewrite .env correctly and atomically (other lines, CRLF,
# `export`, a symlinked .env, file mode), that only RUNNING containers whose
# value is wrong are recreated, and the exit codes status gives to cron.
#
# Uses tests/fakes/docker (no daemon). The .env files here are throwaway
# sandboxes built from .env.example; the real .env is never read.
#
#   bash tests/signups.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "signups.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
not() { ! "$@"; }

SANDBOXES=()
cleanup() { [ "${#SANDBOXES[@]}" -eq 0 ] || rm -rf "${SANDBOXES[@]}"; }
trap cleanup EXIT

# Sandbox: a copy of the scripts, .env from .env.example (secrets are not
# needed here), fake docker on PATH, one env file per fake container.
new_sandbox() {
  SB="$(mktemp -d)"
  SANDBOXES+=("$SB")
  mkdir -p "$SB/scripts" "$SB/bin" "$SB/cenv"
  cp "$REPO/scripts/lib.sh" "$REPO/scripts/signups.sh" "$SB/scripts/"
  cp "$REPO/tests/fakes/docker" "$SB/bin/docker"
  chmod +x "$SB/scripts/signups.sh" "$SB/bin/docker"
  cp "$REPO/.env.example" "$SB/.env"
  E="$SB/.env"
  : > "$SB/docker.log"
  export FAKE_LOG="$SB/docker.log" FAKE_CONTAINER_ENV="$SB/cenv" FAKE_RUNNING=""
  unset FAKE_FAIL_ON
}
# Container $1 running with environment lines $2...
run_container() {
  local c="$1"; shift
  printf '%s\n' "$@" > "$SB/cenv/$c"
  FAKE_RUNNING="${FAKE_RUNNING:+$FAKE_RUNNING }$c"
}
sig() { PATH="$SB/bin:$PATH" "$SB/scripts/signups.sh" "$@"; }
run() { set +e; OUT="$(sig "$@" 2>&1)"; RC=$?; set -e; }
val() { (. "$SB/scripts/lib.sh"; env_get "$E" "$1"); }
compose_ups() { grep '^compose up' "$SB/docker.log" || true; }

# --- status on a fresh .env (.env.example: everything open) -------------------
new_sandbox
run status
check "fresh .env: status exits 2 (open)" [ "$RC" -eq 2 ]
for s in vaultwarden plausible penpot open-webui; do
  check "fresh .env: $s reported OPEN" grep -Eq "$s +OPEN +\.env" <<< "$OUT"
done
check "fresh .env: suggests the lock command" grep -q 'signups.sh lock' <<< "$OUT"
run
check "no argument means status" [ "$RC" -eq 2 ]

# --- lock: every service, nothing running ---------------------------------------
new_sandbox
printf '# trailing comment kept\nEXTRA=keep me\n' >> "$E"
cp "$E" "$SB/before"
run lock
check "lock: exits 0" [ "$RC" -eq 0 ]
check "lock: VW_SIGNUPS_ALLOWED=false" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
check "lock: PLAUSIBLE_DISABLE_REGISTRATION=true" [ "$(val PLAUSIBLE_DISABLE_REGISTRATION)" = true ]
check "lock: OPENWEBUI_ENABLE_SIGNUP=false" [ "$(val OPENWEBUI_ENABLE_SIGNUP)" = false ]
check "lock: penpot gets disable-registration (registration is ON by default in Penpot)" \
  grep -qw disable-registration <<< "$(val PENPOT_FLAGS)"
check "lock: penpot loses enable-registration" not grep -qw enable-registration <<< "$(val PENPOT_FLAGS)"
check "lock: penpot keeps its other flags, in order" \
  [ "$(val PENPOT_FLAGS)" = "enable-login-with-password disable-email-verification disable-secure-session-cookies enable-prepl-server enable-mcp disable-registration" ]
check "lock: only the four lines changed" \
  [ "$(diff "$SB/before" "$E" | grep -c '^[<>]')" -eq 8 ]
check "lock: comments and other keys untouched" grep -qx 'EXTRA=keep me' "$E"
check "lock: .env is 0600" [ "$(stat -c %a "$E")" = 600 ]
check "lock: no temp file left" [ -z "$(find "$SB" -maxdepth 1 -name '.env.tmp.*')" ]
check "lock: nothing running, nothing recreated" [ -z "$(compose_ups)" ]
check "lock: says it takes effect when started" grep -q 'vaultwarden: not running' <<< "$OUT"
run status
check "after lock: status exits 0" [ "$RC" -eq 0 ]
check "after lock: every service closed" [ "$(grep -c ' closed  .env' <<< "$OUT")" -eq 4 ]
cp "$E" "$SB/locked"
run lock
check "lock twice: exits 0" [ "$RC" -eq 0 ]
check "lock twice: .env byte-identical" cmp -s "$SB/locked" "$E"
check "lock twice: says already closed" grep -q 'vaultwarden: already closed' <<< "$OUT"

# --- the compose value with spaces is read back as one value --------------------
check "penpot flags unquoted (as .env.example writes them)" grep -q '^PENPOT_FLAGS=enable-login' "$E"

# --- lock: recreates only running containers with the wrong value -------------
new_sandbox
run_container donalabs-vaultwarden "SIGNUPS_ALLOWED=true" "DOMAIN=x"
run_container donalabs-penpot-backend "PENPOT_FLAGS=enable-registration enable-login-with-password"
run_container donalabs-open-webui "ENABLE_SIGNUP=false"      # already closed live
run lock
check "lock: running vaultwarden and penpot-backend recreated, no deps" \
  grep -qx 'compose up -d --no-deps vaultwarden penpot-backend' <<< "$(compose_ups)"
check "lock: a running container already closed is not recreated" not grep -q 'open-webui' <<< "$(compose_ups)"
check "lock: stopped penpot-frontend is not started" not grep -q 'penpot-frontend' <<< "$(compose_ups)"
check "lock: stopped plausible is not started" not grep -qw 'plausible' <<< "$(compose_ups)"

# --- a container that runs an older value than .env (hand-edited, not recreated)
new_sandbox
sig lock --no-apply >/dev/null        # .env: every service closed
run_container donalabs-vaultwarden "SIGNUPS_ALLOWED=true"
run_container donalabs-open-webui "ENABLE_SIGNUP=false"
run status
check "stale container: .env all closed, yet status exits 2" [ "$RC" -eq 2 ]
check "stale container: the up-to-date container is reported closed" \
  grep -Eq 'closed +running donalabs-open-webui' <<< "$OUT"
check "stale container: no stale warning for the up-to-date one" \
  not grep -q 'donalabs-open-webui runs a value older' <<< "$OUT"
rm "$SB/cenv/donalabs-vaultwarden"; FAKE_RUNNING="donalabs-open-webui"
run status
check "only up-to-date containers and .env closed: status exits 0" [ "$RC" -eq 0 ]
run_container donalabs-vaultwarden "SIGNUPS_ALLOWED=true"
run status
check "stale container: status exits 2 although .env is closed" [ "$RC" -eq 2 ]
check "stale container: reported OPEN as running" grep -Eq 'OPEN +running donalabs-vaultwarden' <<< "$OUT"
check "stale container: says to recreate it" grep -q 'donalabs-vaultwarden runs a value older than .env' <<< "$OUT"
cp "$E" "$SB/before"
run lock vaultwarden
check "stale container: lock leaves .env alone" cmp -s "$SB/before" "$E"
check "stale container: but recreates it" grep -qx 'compose up -d --no-deps vaultwarden' <<< "$(compose_ups)"

# --- a container that cannot be inspected is recreated (safe side) -------------
new_sandbox
FAKE_RUNNING="donalabs-open-webui"      # running, but no env file: inspect fails
run lock open-webui
check "uninspectable container: recreated" grep -qx 'compose up -d --no-deps open-webui' <<< "$(compose_ups)"
run status
check "uninspectable container: status says so" grep -q 'donalabs-open-webui: cannot inspect it' <<< "$OUT"

# --- compose failure: clear error, exit 1, .env already updated ----------------
new_sandbox
run_container donalabs-vaultwarden "SIGNUPS_ALLOWED=true"
export FAKE_FAIL_ON='^compose up'
run lock vaultwarden
unset FAKE_FAIL_ON
check "compose fails: exit 1" [ "$RC" -eq 1 ]
check "compose fails: prints the retry command" grep -q 'Retry: docker compose up -d --no-deps vaultwarden' <<< "$OUT"
check "compose fails: .env was updated" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]

# --- Docker unreachable: .env is written, the failure says what is left ------
new_sandbox
export FAKE_FAIL_ON='^ps'
run lock vaultwarden
check "docker unreachable: exit 1" [ "$RC" -eq 1 ]
check "docker unreachable: .env updated" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
check "docker unreachable: says containers were not checked" grep -q 'Docker is unreachable' <<< "$OUT"
check "docker unreachable: nothing recreated" [ -z "$(compose_ups)" ]
run status
unset FAKE_FAIL_ON
check "docker unreachable: status still reads .env" grep -q 'running containers not checked' <<< "$OUT"

# --- --no-apply ---------------------------------------------------------------
new_sandbox
run_container donalabs-vaultwarden "SIGNUPS_ALLOWED=true"
run lock --no-apply
check "--no-apply: exit 0" [ "$RC" -eq 0 ]
check "--no-apply: .env changed" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
check "--no-apply: nothing recreated" [ -z "$(compose_ups)" ]
check "--no-apply: says the containers keep the old value" grep -q 'keep the old value' <<< "$OUT"

# --- unlock: one service, needs to be named -----------------------------------
new_sandbox
sig lock --no-apply >/dev/null
run unlock
check "unlock without a service: exit 1" [ "$RC" -eq 1 ]
check "unlock without a service: .env untouched (all closed)" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
run unlock penpot --no-apply
check "unlock penpot: exit 0" [ "$RC" -eq 0 ]
check "unlock penpot: enable-registration first, disable-registration gone" \
  [ "$(val PENPOT_FLAGS)" = "enable-registration enable-login-with-password disable-email-verification disable-secure-session-cookies enable-prepl-server enable-mcp" ]
check "unlock penpot: the others stay closed" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
check "unlock penpot: warns that signups are open" grep -q 'signups are OPEN for: penpot' <<< "$OUT"
run unlock vaultwarden plausible open-webui --no-apply
check "unlock several: VW true / Plausible false / Open WebUI true" \
  [ "$(val VW_SIGNUPS_ALLOWED)/$(val PLAUSIBLE_DISABLE_REGISTRATION)/$(val OPENWEBUI_ENABLE_SIGNUP)" = "true/false/true" ]

# A glob character in PENPOT_FLAGS is kept literally, never expanded to the
# names of files in the current directory.
new_sandbox
sed -i -E 's/^PENPOT_FLAGS=.*/PENPOT_FLAGS="enable-registration enable-mcp *"/' "$E"
touch "$SB/scripts/glob-canary"
set +e; OUT="$(cd "$SB/scripts" && sig lock penpot --no-apply 2>&1)"; RC=$?; set -e
check "lock penpot with '*' in PENPOT_FLAGS: exit 0" [ "$RC" -eq 0 ]
check "lock penpot with '*' in PENPOT_FLAGS: kept literally, not globbed" \
  [ "$(val PENPOT_FLAGS)" = "enable-mcp * disable-registration" ]

# --- which values count as closed ---------------------------------------------
# Each case: service|key|value|expected (closed or open). Unknown values must
# be reported OPEN: that is the safe side for a security check.
new_sandbox
while IFS='|' read -r svc key value expect; do
  [ -n "$svc" ] || continue
  cp "$REPO/.env.example" "$E"
  sed -i "/^$key=/d" "$E"
  case "$value" in
    '<absent>') ;;
    '<empty>') value=""; printf '%s=\n' "$key" >> "$E" ;;
    *) printf '%s=%s\n' "$key" "$value" >> "$E" ;;
  esac
  OUT="$(sig status 2>&1 || true)"
  if [ "$expect" = closed ]; then
    check "$svc $key='$value' counts as closed" grep -Eq "$svc +closed" <<< "$OUT"
  else
    check "$svc $key='$value' counts as OPEN" grep -Eq "$svc +OPEN" <<< "$OUT"
  fi
done <<'CASES'
vaultwarden|VW_SIGNUPS_ALLOWED|false|closed
vaultwarden|VW_SIGNUPS_ALLOWED|FALSE|closed
vaultwarden|VW_SIGNUPS_ALLOWED|true|open
vaultwarden|VW_SIGNUPS_ALLOWED|<empty>|open
vaultwarden|VW_SIGNUPS_ALLOWED|<absent>|open
vaultwarden|VW_SIGNUPS_ALLOWED|maybe|open
plausible|PLAUSIBLE_DISABLE_REGISTRATION|true|closed
plausible|PLAUSIBLE_DISABLE_REGISTRATION|invite_only|closed
plausible|PLAUSIBLE_DISABLE_REGISTRATION|TRUE|open
plausible|PLAUSIBLE_DISABLE_REGISTRATION|false|open
plausible|PLAUSIBLE_DISABLE_REGISTRATION|<absent>|open
open-webui|OPENWEBUI_ENABLE_SIGNUP|false|closed
open-webui|OPENWEBUI_ENABLE_SIGNUP|False|closed
open-webui|OPENWEBUI_ENABLE_SIGNUP|True|open
open-webui|OPENWEBUI_ENABLE_SIGNUP|<empty>|open
penpot|PENPOT_FLAGS|enable-login-with-password|open
penpot|PENPOT_FLAGS|disable-registration enable-login-with-password|closed
penpot|PENPOT_FLAGS|'disable-registration enable-mcp'|closed
penpot|PENPOT_FLAGS|enable-registration disable-registration|open
penpot|PENPOT_FLAGS|<empty>|open
penpot|PENPOT_FLAGS|<absent>|open
CASES
check "status shows only the four signup settings, no secret keys" \
  not grep -Eq 'PASSWORD|SECRET|TOKEN|KEY=' <<< "$(sig status 2>&1 || true)"

# --- .env format: CRLF, export prefix, quotes, duplicates, missing key --------
new_sandbox
{
  printf 'export VW_SIGNUPS_ALLOWED="true"\r\n'
  printf 'OTHER=1\r\n'
  printf "  PLAUSIBLE_DISABLE_REGISTRATION='false' # first\r\n"
  printf 'PLAUSIBLE_DISABLE_REGISTRATION=false\r\n'
  printf 'PENPOT_FLAGS=enable-registration enable-mcp\r\n'
} > "$E"
run lock --no-apply
check "CRLF: every line still ends in CRLF" \
  [ "$(grep -c $'\r$' "$E")" -eq "$(wc -l < "$E")" ]
check "export prefix kept" grep -q $'^export VW_SIGNUPS_ALLOWED=false\r$' "$E"
check "indentation kept, every duplicate rewritten" [ "$(grep -c 'PLAUSIBLE_DISABLE_REGISTRATION=true' "$E")" -eq 2 ]
check "missing key appended (CRLF)" grep -q $'^OPENWEBUI_ENABLE_SIGNUP=false\r$' "$E"
check "values read back as Compose would" \
  [ "$(val VW_SIGNUPS_ALLOWED)/$(val PLAUSIBLE_DISABLE_REGISTRATION)/$(val PENPOT_FLAGS)" = "false/true/enable-mcp disable-registration" ]
check "untouched line kept" grep -q $'^OTHER=1\r$' "$E"

# A last line without a trailing newline.
new_sandbox
printf 'A=1\nVW_SIGNUPS_ALLOWED=true' > "$E"
run lock vaultwarden --no-apply
check "no trailing newline: key rewritten" [ "$(val VW_SIGNUPS_ALLOWED)" = false ]
check "no trailing newline: other line kept" grep -qx 'A=1' "$E"

# --- symlinked .env: the target is updated, the link stays ---------------------
new_sandbox
mkdir "$SB/secrets"
mv "$E" "$SB/secrets/env"
ln -s "$SB/secrets/env" "$E"
run lock vaultwarden --no-apply
check "symlinked .env: still a symlink" [ -L "$E" ]
check "symlinked .env: target updated" grep -qx 'VW_SIGNUPS_ALLOWED=false' "$SB/secrets/env"

# --- argument errors never touch .env ----------------------------------------
new_sandbox
cp "$E" "$SB/before"
for args in "lock calcom" "lock --force" "frobnicate" "status vaultwarden"; do
  # shellcheck disable=SC2086  # split the argument list on purpose
  run $args
  check "'$args': exit 1" [ "$RC" -eq 1 ]
  check "'$args': .env untouched" cmp -s "$SB/before" "$E"
done
run lock vaultwarden vaultwarden --no-apply
check "a service named twice is handled once" [ "$(grep -c 'vaultwarden: signups closed' <<< "$OUT")" -eq 1 ]

# --- differential: the real compose files read the locked .env as intended -----
# The fake docker cannot tell whether Compose sees the value signups.sh wrote,
# so run the real `docker compose config` over the repo's compose files when it
# is available (the CI runner has it; no daemon needed).
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1 \
   || ! command -v python3 >/dev/null 2>&1 || docker compose version 2>/dev/null | grep -q fake; then
  printf '  skip  %s\n' "docker compose CLI or python3 not available"
else
  new_sandbox
  D="$SB/repo"; mkdir -p "$D"
  cp -r "$REPO/services" "$REPO/docker-compose.yml" "$D/"
  mkdir -p "$D/scripts"; cp "$SB/scripts/"*.sh "$D/scripts/"
  { cat "$E"; printf 'OTHER_LINE=1\r\n'; } > "$D/.env"   # a CRLF line on the way
  ( cd "$D" && ./scripts/signups.sh lock --no-apply >/dev/null )
  if ! ( cd "$D" && docker compose config --format json ) > "$SB/compose.json" 2> "$SB/compose.err"; then
    fail "docker compose config ran on the locked .env" "$(head -3 "$SB/compose.err")"
  else
    got="$(python3 -I - "$SB/compose.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))["services"]
print(s["vaultwarden"]["environment"]["SIGNUPS_ALLOWED"])
print(s["plausible"]["environment"]["DISABLE_REGISTRATION"])
print(s["open-webui"]["environment"]["ENABLE_SIGNUP"])
for c in ("penpot-frontend", "penpot-backend"):
    f = s[c]["environment"]["PENPOT_FLAGS"].split()
    print("disable" if "disable-registration" in f and "enable-registration" not in f else "ENABLED")
PY
)"
    check "compose config: vaultwarden/plausible/open-webui/penpot x2 all closed" \
      [ "$(tr '\n' ' ' <<< "$got")" = "false true false disable disable " ]
  fi
fi

# --- no .env ---------------------------------------------------------------------
new_sandbox
rm "$E"
run status
check "no .env: exit 1 with the generate-secrets hint" \
  bash -c '[ "$1" -eq 1 ] && grep -q generate-secrets <<< "$2"' _ "$RC" "$OUT"

echo
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
