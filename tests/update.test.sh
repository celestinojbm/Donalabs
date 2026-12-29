#!/usr/bin/env bash
# Tests for update.sh's pre-update backup: an update must not run while another
# backup (e.g. the cron job) holds backups/.backup.lock, because it would have
# no backup of its own and would recreate containers in the middle of the other
# one. Other backup failures keep the old behaviour (warn and continue). Uses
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
EOF
  export FAKE_RUNNING="$ALL_PG $ALL_APPS" FAKE_VOLUMES="$ALL_VOLS"
  export FAKE_PGDUMP_FAIL="" FAKE_TAR_FAIL="" FAKE_LOG="$SB/docker.log"
  : > "$FAKE_LOG"
  unset BACKUP_RETENTION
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

echo "update.sh"

# --- 1. normal update: backup, then pull + recreate -----------------------------
new_sandbox
run_update
check "update exits 0" [ "$RC" -eq 0 ]
check "update took a backup" [ "$(count_dirs)" -eq 1 ]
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
run_update --no-backup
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

echo
echo "update.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
