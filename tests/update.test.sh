#!/usr/bin/env bash
# Tests for update.sh's pre-update backup: an update must not run while another
# backup (e.g. the cron job) holds backups/.backup.lock, because it would have
# no backup of its own and would recreate containers in the middle of the other
# one. Other backup failures keep the old behaviour (warn and continue), except
# for Open WebUI: its database migrations cannot be undone, so it is never updated
# without a pinned tag and a fresh consistent backup of its volume. Uses
# tests/fakes/docker, so no Docker daemon is needed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

ALL_PG="donalabs-calcom-db donalabs-plausible-db donalabs-penpot-db donalabs-n8n-db"
ALL_APPS="donalabs-vaultwarden donalabs-open-webui donalabs-n8n donalabs-plausible donalabs-penpot-backend"
ALL_VOLS="donalabs_vaultwarden_data donalabs_open_webui_data donalabs_n8n_data donalabs_penpot_assets donalabs_plausible_data donalabs_plausible_event_data"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }

new_sandbox() {
  SB="$(mktemp -d)"
  mkdir -p "$SB/scripts" "$SB/backups" "$SB/bin"
  cp "$REPO/update.sh" "$REPO/backup.sh" "$SB/"
  cp "$REPO/scripts/lib.sh" "$SB/scripts/"
  cp "$HERE/fakes/docker" "$SB/bin/docker"
  chmod +x "$SB/bin/docker" "$SB/update.sh" "$SB/backup.sh"
  cat > "$SB/.env" <<'EOF'
CALCOM_DB_USER=calcom
CALCOM_DB_NAME=calendso
PLAUSIBLE_DB_USER=plausible
PLAUSIBLE_DB_NAME=plausible_db
PENPOT_DB_USER=penpot
PENPOT_DB_NAME=penpot
N8N_DB_USER=n8n
N8N_DB_NAME=n8n
OPENWEBUI_IMAGE_TAG=v0.10.2
EOF
  export FAKE_RUNNING="$ALL_PG $ALL_APPS" FAKE_VOLUMES="$ALL_VOLS"
  export FAKE_PGDUMP_FAIL="" FAKE_TAR_FAIL="" FAKE_LOG="$SB/docker.log"
  : > "$FAKE_LOG"
  export FAKE_STOP_FAIL="" FAKE_FAIL_ON=""
  unset BACKUP_RETENTION OPENWEBUI_BACKUP_RETENTION OPENWEBUI_BACKUP_MAX_AGE_MIN OPENWEBUI_IMAGE_TAG
}

run_update() {
  set +e
  OUT="$(PATH="$SB/bin:$PATH" "$SB/update.sh" "$@" 2>&1)"
  RC=$?
  set -e
}

pulled() { grep -q '^compose pull' "$FAKE_LOG"; }
recreated() { grep -q '^compose up' "$FAKE_LOG"; }
count_dirs() { find "$SB/backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '; }
# count_scope SCOPE: backups of that kind ("" = full).
count_scope() {
  local d n=0
  for d in "$SB/backups"/*/; do
    [ -d "$d" ] || continue
    [ "$(sed -n 's/^scope //p' "$d/MANIFEST.txt")" != "$1" ] || n=$((n+1))
  done
  echo "$n"
}
untouched() { ! pulled && ! recreated; }

echo "update.sh"

# --- 1. normal update: backup, then pull + recreate -----------------------------
new_sandbox
run_update
check "update exits 0" [ "$RC" -eq 0 ]
check "update took a full backup" [ "$(count_scope '')" -eq 1 ]
check "update took Open WebUI's own backup too" [ "$(count_scope open-webui)" -eq 1 ]
check "only Open WebUI was stopped" [ "$(grep '^stop' "$FAKE_LOG")" = "stop donalabs-open-webui" ]
check "Open WebUI was started again" grep -qx 'start donalabs-open-webui' "$FAKE_LOG"
check "update pulled" pulled
check "update recreated" recreated
rm -rf "$SB"

# --- 2. another backup holds the lock: do not update ------------------------------
new_sandbox
exec 8>>"$SB/backups/.backup.lock"
flock -n 8
run_update
check "backup running elsewhere: update exits 1" [ "$RC" -eq 1 ]
check "backup running elsewhere: nothing pulled" bash -c '! grep -q "^compose pull" "$1"' _ "$FAKE_LOG"
check "backup running elsewhere: nothing recreated" bash -c '! grep -q "^compose up" "$1"' _ "$FAKE_LOG"
check "backup running elsewhere: says why" grep -q 'not updating while it runs' <<< "$OUT"
: > "$FAKE_LOG"
run_update --no-backup n8n
check "--no-backup still updates while a backup runs" bash -c '[ "$1" -eq 0 ] && grep -q "^compose up" "$2"' _ "$RC" "$FAKE_LOG"
exec 8>&-
rm -rf "$SB"

# --- 3. an incomplete backup keeps the old behaviour: warn and continue ------------
new_sandbox
export FAKE_RUNNING=""   # stack stopped: backup.sh exits 1
run_update
check "incomplete backup: update still exits 0" [ "$RC" -eq 0 ]
check "incomplete backup: warns" grep -q 'backup failed' <<< "$OUT"
check "incomplete backup: update still recreates" recreated
rm -rf "$SB"

# --- 4. Open WebUI is never updated without a way back ----------------------------
new_sandbox
run_update n8n
check "another service alone: one full backup, none of Open WebUI" [ "$(count_scope '')/$(count_scope open-webui)" = "1/0" ]
rm -rf "$SB"

new_sandbox
run_update open-webui
check "open-webui alone: exits 0" [ "$RC" -eq 0 ]
check "open-webui alone: only its own backup" [ "$(count_scope '')/$(count_scope open-webui)" = "0/1" ]
check "open-webui alone: recreated" recreated
rm -rf "$SB"

new_sandbox
run_update --no-backup open-webui
check "--no-backup without a recent copy: refuses Open WebUI" [ "$RC" -eq 1 ]
check "--no-backup without a recent copy: nothing touched" untouched
PATH="$SB/bin:$PATH" "$SB/backup.sh" >/dev/null 2>&1
run_update --no-backup open-webui
check "a full backup taken with the apps running does not count" [ "$RC" -eq 1 ]
PATH="$SB/bin:$PATH" "$SB/backup.sh" --consistent --only open-webui >/dev/null 2>&1
run_update --no-backup open-webui
check "--no-backup accepts a recent consistent copy" [ "$RC" -eq 0 ]
for d in "$SB/backups"/*/; do touch -d '2 hours ago' "$d/MANIFEST.txt"; done
: > "$FAKE_LOG"
run_update --no-backup open-webui
check "a copy older than the limit is refused" [ "$RC" -eq 1 ]
check "a copy older than the limit: nothing touched" untouched
rm -rf "$SB"

new_sandbox
run_update --no-backup
check "--no-backup on the whole stack also needs that copy" bash -c '[ "$1" -eq 1 ]' _ "$RC"
rm -rf "$SB"

new_sandbox
export FAKE_TAR_FAIL=donalabs_open_webui_data
run_update
check "failed copy of Open WebUI: exits 1" [ "$RC" -eq 1 ]
check "failed copy of Open WebUI: nothing touched" untouched
rm -rf "$SB"

new_sandbox
export FAKE_STOP_FAIL=donalabs-open-webui
run_update open-webui
check "container that will not stop: the copy is not trusted" [ "$RC" -eq 1 ]
check "container that will not stop: nothing touched" untouched
rm -rf "$SB"

for tag in latest main "" 0.10.2 v0.10; do
  new_sandbox
  sed -i "s/^OPENWEBUI_IMAGE_TAG=.*/OPENWEBUI_IMAGE_TAG=$tag/" "$SB/.env"
  run_update
  check "tag '$tag' is refused before any backup" bash -c '[ "$1" -eq 1 ] && [ "$2" -eq 0 ]' _ "$RC" "$(count_dirs)"
  rm -rf "$SB"
done

new_sandbox
export FAKE_VOLUMES="${ALL_VOLS/donalabs_open_webui_data /}"
run_update open-webui
check "fresh install (no volume yet): updates without a copy" bash -c '[ "$1" -eq 0 ]' _ "$RC"
rm -rf "$SB"

new_sandbox
export FAKE_FAIL_ON='^volume ls'
run_update
check "volumes cannot be listed: refuses" [ "$RC" -eq 1 ]
check "volumes cannot be listed: nothing touched" untouched
rm -rf "$SB"

echo
echo "update.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
