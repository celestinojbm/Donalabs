#!/usr/bin/env bash
# Tests for backup_is_complete (scripts/lib.sh), the one rule that decides
# whether a backup is complete, and for its two callers agreeing on it:
#
#   * backup.sh retention: which old backups count as good (and so may push the
#     oldest good one out of the BACKUP_RETENTION window);
#   * scripts/restore.sh: which backups it restores without --allow-incomplete.
#
# They used to judge a partial backup differently: retention treated a folder
# with no STATUS line as good while restore.sh refused it, so interrupted runs
# could rotate away every backup restore.sh would accept.
#
#   1. backup_is_complete on fixed MANIFEST.txt fixtures;
#   2. the same real backup, with its STATUS line left as is, removed, or set to
#      a failed value, through restore.sh and through backup.sh retention: both
#      must give the verdict backup_is_complete gives.
#
# Runs against tests/fakes/docker — no Docker daemon needed.
#
#   bash tests/backup-complete.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

ALL_PG="donalabs-calcom-db donalabs-plausible-db donalabs-penpot-db donalabs-n8n-db"
ALL_APPS="donalabs-vaultwarden donalabs-open-webui donalabs-n8n donalabs-plausible donalabs-plausible-clickhouse donalabs-penpot-backend donalabs-penpot-frontend"
ALL_VOLS="donalabs_vaultwarden_data donalabs_open_webui_data donalabs_n8n_data donalabs_penpot_assets donalabs_plausible_data donalabs_plausible_event_data"
VOLUME_USERS="donalabs_vaultwarden_data=donalabs-vaultwarden donalabs_open_webui_data=donalabs-open-webui donalabs_n8n_data=donalabs-n8n donalabs_penpot_assets=donalabs-penpot-frontend,donalabs-penpot-backend donalabs_plausible_data=donalabs-plausible donalabs_plausible_event_data=donalabs-plausible-clickhouse"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
# eq NAME EXPECTED ACTUAL
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }

SANDBOXES=()
cleanup() { [ "${#SANDBOXES[@]}" -eq 0 ] || rm -rf "${SANDBOXES[@]}"; }
trap cleanup EXIT

new_sandbox() {
  SB="$(mktemp -d)"
  SANDBOXES+=("$SB")
  mkdir -p "$SB/scripts" "$SB/backups" "$SB/bin" "$SB/vols" "$SB/psql" "$SB/fixtures"
  cp "$REPO/backup.sh" "$SB/"
  cp "$REPO/scripts/lib.sh" "$REPO/scripts/restore.sh" "$SB/scripts/"
  cp "$HERE/fakes/docker" "$SB/bin/docker"
  chmod +x "$SB/bin/docker" "$SB/backup.sh" "$SB/scripts/restore.sh"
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
  local v
  for v in $ALL_VOLS; do mkdir -p "$SB/vols/$v"; echo "data of $v" > "$SB/vols/$v/data.txt"; done
  export FAKE_RUNNING="$ALL_PG $ALL_APPS" FAKE_VOLUMES="$ALL_VOLS"
  export FAKE_VOLUME_USERS="$VOLUME_USERS" FAKE_VOLROOT="$SB/vols" FAKE_PSQL_DIR="$SB/psql"
  export FAKE_PGDUMP_FAIL="" FAKE_TAR_FAIL="" FAKE_PSQL_FAIL="" FAKE_STOP_FAIL="" FAKE_LOG="$SB/docker.log"
  unset BACKUP_RETENTION RESTORE_KEEP_PREVIOUS
}

# is_complete DIR -> prints "complete" or "incomplete" per backup_is_complete.
# A broken lib.sh shows up as a wrong verdict, not an aborted file.
is_complete() {
  if ( . "$SB/scripts/lib.sh" && backup_is_complete "$1" ) 2>/dev/null; then echo complete; else echo incomplete; fi
}

# manifest NAME CONTENT -> a fixture backup dir whose MANIFEST.txt is CONTENT
# (printf format); prints its path. CONTENT "<none>" = no MANIFEST.txt at all.
manifest() {
  local d="$SB/fixtures/$1"
  mkdir -p "$d"
  # shellcheck disable=SC2059  # CONTENT is a printf format on purpose (\n, \r)
  [ "$2" = "<none>" ] || printf "$2" > "$d/MANIFEST.txt"
  printf '%s' "$d"
}

# --- 1. the rule itself ----------------------------------------------------------
echo "backup_is_complete"
new_sandbox
eq "STATUS: COMPLETE is complete"                complete   "$(is_complete "$(manifest ok 'pg   x\nSTATUS: COMPLETE\n')")"
eq "no STATUS line is incomplete"                incomplete "$(is_complete "$(manifest nostatus 'pg   x\nenv  .env -> env.backup\n')")"
eq "STATUS: INCOMPLETE is incomplete"            incomplete "$(is_complete "$(manifest incomplete 'SKIP pg x\nSTATUS: INCOMPLETE\n')")"
eq "STATUS: FAILED (not COMPLETE) is incomplete" incomplete "$(is_complete "$(manifest failed 'pg   x\nSTATUS: FAILED\n')")"
eq "STATUS: ok (not COMPLETE) is incomplete"     incomplete "$(is_complete "$(manifest okword 'pg   x\nSTATUS: ok\n')")"
eq "empty STATUS value is incomplete"            incomplete "$(is_complete "$(manifest emptyval 'pg   x\nSTATUS: \n')")"
eq "lowercase complete is incomplete"            incomplete "$(is_complete "$(manifest lower 'STATUS: complete\n')")"
eq "no MANIFEST.txt is incomplete"               incomplete "$(is_complete "$(manifest nomanifest '<none>')")"
eq "empty MANIFEST.txt is incomplete"            incomplete "$(is_complete "$(manifest empty '')")"
eq "missing directory is incomplete"             incomplete "$(is_complete "$SB/fixtures/does-not-exist")"
eq "last STATUS wins: COMPLETE then INCOMPLETE"  incomplete "$(is_complete "$(manifest lastbad 'STATUS: COMPLETE\nSTATUS: INCOMPLETE\n')")"
eq "last STATUS wins: INCOMPLETE then COMPLETE"  complete   "$(is_complete "$(manifest lastgood 'STATUS: INCOMPLETE\nSTATUS: COMPLETE\n')")"
eq "STATUS: COMPLETE without final newline"      complete   "$(is_complete "$(manifest nonl 'pg   x\nSTATUS: COMPLETE')")"
eq "STATUS: COMPLETE with CRLF ending"           complete   "$(is_complete "$(manifest crlf 'pg   x\r\nSTATUS: COMPLETE\r\n')")"
eq "a quoted STATUS mid-line does not count"     incomplete "$(is_complete "$(manifest midline 'note: STATUS: COMPLETE\n')")"
eq "backup_status prints the value" "FAILED" "$( . "$SB/scripts/lib.sh" && backup_status "$SB/fixtures/failed")"
eq "backup_status prints nothing without STATUS" "" "$( . "$SB/scripts/lib.sh" && backup_status "$SB/fixtures/nostatus")"

# --- 2. restore.sh and retention agree ------------------------------------------
# For each variant of one real backup:
#   restore: does restore.sh (no --allow-incomplete) accept it?
#   retention: placed between the new run and one older complete backup with
#     BACKUP_RETENTION=2, does it count as good? Good -> the window (new + it) is
#     full and the older complete backup is pruned; not good -> both survive.
echo
echo "restore.sh and backup.sh retention judge a partial backup the same way"

# variant_manifest KIND DIR: turn a real COMPLETE backup into KIND.
variant_manifest() {
  case "$1" in
    complete)  ;;
    no-status) sed -i '/^STATUS:/d' "$2/MANIFEST.txt" ;;
    failed)    sed -i 's/^STATUS: .*/STATUS: FAILED/' "$2/MANIFEST.txt" ;;
  esac
}

for kind in complete no-status failed; do
  expected=incomplete; [ "$kind" = complete ] && expected=complete
  new_sandbox

  # One real backup, made complete by backup.sh, then changed into $kind.
  set +e; OUT="$(PATH="$SB/bin:$PATH" "$SB/backup.sh" 2>&1)"; RC=$?; set -e
  BK="$(find "$SB/backups" -mindepth 1 -maxdepth 1 -type d | head -1)"
  check "[$kind] setup: backup.sh made a complete backup" bash -c "[ $RC -eq 0 ] && grep -qx 'STATUS: COMPLETE' '$BK/MANIFEST.txt'"
  variant_manifest "$kind" "$BK"
  eq "[$kind] backup_is_complete says $expected" "$expected" "$(is_complete "$BK")"

  # restore.sh's verdict.
  : > "$FAKE_LOG"
  set +e; OUT="$(PATH="$SB/bin:$PATH" "$SB/scripts/restore.sh" "$BK" 2>&1 <<< yes)"; RC=$?; set -e
  if grep -q 'refusing to restore a backup that is not known to be complete' <<< "$OUT"; then restore=incomplete
  elif [ "$RC" -eq 0 ]; then restore=complete
  else restore="error (exit $RC)"; fi
  eq "[$kind] restore.sh treats it as $expected" "$expected" "$restore"
  if [ "$restore" = incomplete ]; then
    check "[$kind] restore.sh touched nothing" bash -c "! grep -Eq '^(exec |run |stop |start )' '$FAKE_LOG'"
  fi
  case "$kind" in
    no-status) check "[$kind] restore.sh says there is no STATUS line" grep -q 'has no STATUS line' <<< "$OUT" ;;
    failed)    check "[$kind] restore.sh names the STATUS it found" grep -q 'MANIFEST.txt says STATUS: FAILED' <<< "$OUT" ;;
  esac

  # Retention's verdict on the same backup.
  mv "$BK" "$SB/backups/20200201-000000"; touch -d "1 day ago" "$SB/backups/20200201-000000"
  old="$SB/backups/20200101-000000"; mkdir -p "$old"
  printf 'old\nSTATUS: COMPLETE\n' > "$old/MANIFEST.txt"; touch -d "10 days ago" "$old"
  export BACKUP_RETENTION=2
  set +e; OUT="$(PATH="$SB/bin:$PATH" "$SB/backup.sh" 2>&1)"; RC=$?; set -e
  check "[$kind] retention run exits 0" [ "$RC" -eq 0 ]
  check "[$kind] the variant itself is never pruned (it is the newest old one)" [ -d "$SB/backups/20200201-000000" ]
  if [ -d "$old" ]; then retention=incomplete; else retention=complete; fi
  eq "[$kind] retention treats it as $expected" "$expected" "$retention"
  eq "[$kind] restore.sh and retention agree" "$restore" "$retention"
done

echo
echo "backup_is_complete: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
