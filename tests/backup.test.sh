#!/usr/bin/env bash
# Tests for backup.sh: completeness verdict, exit status, retention safety and
# --consistent restarts. Runs against tests/fakes/docker — no Docker daemon needed.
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

# Fresh copy of the repo bits backup.sh needs, a .env and the fake docker on PATH.
new_sandbox() {
  SB="$(mktemp -d)"
  mkdir -p "$SB/scripts" "$SB/backups" "$SB/bin"
  cp "$REPO/backup.sh" "$SB/"
  cp "$REPO/scripts/lib.sh" "$SB/scripts/"
  cp "$HERE/fakes/docker" "$SB/bin/docker"
  chmod +x "$SB/bin/docker" "$SB/backup.sh"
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
  unset BACKUP_RETENTION
}

# Pre-existing backup dirs, oldest first, with real past mtimes.
# old_backups <count> [incomplete]
old_backups() {
  local n="$1" status="${2:-COMPLETE}" i
  for i in $(seq "$n" -1 1); do
    local d="$SB/backups/2020010${i}-000000"
    mkdir -p "$d"
    printf 'old\nSTATUS: %s\n' "$status" > "$d/MANIFEST.txt"
    touch -d "$((i + 10)) days ago" "$d"
  done
}

run_backup() {
  set +e
  OUT="$(PATH="$SB/bin:$PATH" "$SB/backup.sh" "$@" 2>&1)"
  RC=$?
  set -e
}

# The backup this run created (the only dir not named 2020...).
new_dir() { find "$SB/backups" -mindepth 1 -maxdepth 1 -type d ! -name '2020*' | head -1; }
count_dirs() { find "$SB/backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '; }

echo "backup.sh"

# --- 1. everything up: complete, exit 0, all artifacts present -----------------
new_sandbox
run_backup
D="$(new_dir)"
check "complete run exits 0" [ "$RC" -eq 0 ]
check "4 pg dumps written" [ "$(find "$D" -name '*_pg.sql.gz' | wc -l | tr -d ' ')" -eq 4 ]
check "6 volume tarballs written" [ "$(find "$D" -name '*_vol.tar.gz' | wc -l | tr -d ' ')" -eq 6 ]
check "env.backup is mode 600" [ "$(stat -c %a "$D/env.backup")" = "600" ]
check "manifest says COMPLETE" grep -qx 'STATUS: COMPLETE' "$D/MANIFEST.txt"
rm -rf "$SB"

# --- 2. stack stopped: INCOMPLETE, exit 1, good backups NOT rotated away ------
new_sandbox
old_backups 7
export FAKE_RUNNING=""   # every container down (e.g. after ./stop.sh)
run_backup
D="$(new_dir)"
check "stopped stack exits 1" [ "$RC" -eq 1 ]
check "manifest says INCOMPLETE" grep -qx 'STATUS: INCOMPLETE' "$D/MANIFEST.txt"
check "skips are listed in manifest" grep -q '^SKIP pg   donalabs-n8n-db' "$D/MANIFEST.txt"
check "all 7 old backups kept (no prune)" [ "$(find "$SB/backups" -name '2020*' -type d | wc -l | tr -d ' ')" -eq 7 ]
check "output suggests --allow-partial" grep -q -- '--allow-partial' <<< "$OUT"
rm -rf "$SB"

# --- 3. same situation repeated: still never prunes ---------------------------
new_sandbox
old_backups 7
export FAKE_RUNNING=""
for _ in 1 2 3; do run_backup; sleep 1; done
check "3 incomplete runs keep all 7 good backups" [ "$(find "$SB/backups" -name '2020*' -type d | wc -l | tr -d ' ')" -eq 7 ]
rm -rf "$SB"

# --- 4. --allow-partial accepts skips (subset of the stack) -------------------
new_sandbox
old_backups 7
export FAKE_RUNNING="donalabs-n8n-db donalabs-n8n" FAKE_VOLUMES="donalabs_n8n_data"
run_backup --allow-partial
D="$(new_dir)"
check "--allow-partial with skips exits 0" [ "$RC" -eq 0 ]
check "--allow-partial manifest says COMPLETE" grep -qx 'STATUS: COMPLETE' "$D/MANIFEST.txt"
check "retention applied: 7 dirs remain" [ "$(count_dirs)" -eq 7 ]
check "oldest backup pruned" [ ! -d "$SB/backups/20200107-000000" ]
rm -rf "$SB"

# --- 5. real failures are fatal even with --allow-partial ---------------------
new_sandbox
old_backups 7
export FAKE_PGDUMP_FAIL="donalabs-calcom-db"
run_backup --allow-partial
D="$(new_dir)"
check "pg_dump failure exits 1" [ "$RC" -eq 1 ]
check "failed dump file removed" [ ! -e "$D/donalabs-calcom-db_pg.sql.gz" ]
check "failure recorded in manifest" grep -q '^FAIL pg   donalabs-calcom-db' "$D/MANIFEST.txt"
check "no prune after failure" [ "$(find "$SB/backups" -name '2020*' -type d | wc -l | tr -d ' ')" -eq 7 ]
rm -rf "$SB"

new_sandbox
export FAKE_TAR_FAIL="donalabs_vaultwarden_data"
run_backup
check "volume tar failure exits 1" [ "$RC" -eq 1 ]
rm -rf "$SB"

# --- 6. retention counts only good backups ------------------------------------
new_sandbox
old_backups 3                       # 3 good ones, 11-13 days old
for i in 1 2; do                    # 2 newer incomplete ones, 1-2 days old
  d="$SB/backups/2020020${i}-000000"; mkdir -p "$d"
  printf 'STATUS: INCOMPLETE\n' > "$d/MANIFEST.txt"; touch -d "$i days ago" "$d"
done
export BACKUP_RETENTION=3
run_backup
check "complete run exits 0 (retention 3)" [ "$RC" -eq 0 ]
check "newest good old backup kept" [ -d "$SB/backups/20200101-000000" ]
check "2nd good old backup kept" [ -d "$SB/backups/20200102-000000" ]
check "3rd good backup pruned (new + 2 = 3 good)" [ ! -d "$SB/backups/20200103-000000" ]
check "recent incomplete backup 1 kept for inspection" [ -d "$SB/backups/20200201-000000" ]
check "recent incomplete backup 2 kept for inspection" [ -d "$SB/backups/20200202-000000" ]
rm -rf "$SB"

# --- 6b. a folder with no STATUS line is not a good backup --------------------
# A backup killed mid-run (kill -9, power cut) leaves MANIFEST.txt without a
# STATUS line, or no MANIFEST.txt at all. restore.sh refuses it, so retention
# must not count it: two of them used to rotate every complete backup away.
# killed_backup <name> <days ago> [no-manifest]
killed_backup() {
  local d="$SB/backups/$1"
  mkdir -p "$d"
  if [ "${3:-}" != "no-manifest" ]; then printf 'DonaLabs backup %s (UTC)\npg   x\n' "$1" > "$d/MANIFEST.txt"; fi
  touch -d "$2 days ago" "$d"
}

new_sandbox
old_backups 3                                   # 3 complete, 11-13 days old
killed_backup 20200201-000000 1
killed_backup 20200202-000000 2 no-manifest
export BACKUP_RETENTION=3
run_backup
check "killed: complete run exits 0" [ "$RC" -eq 0 ]
check "killed: newest complete backup kept" [ -d "$SB/backups/20200101-000000" ]
check "killed: 2nd complete backup kept" [ -d "$SB/backups/20200102-000000" ]
check "killed: 3rd complete backup pruned (new + 2 = 3 complete)" [ ! -d "$SB/backups/20200103-000000" ]
check "killed: recent folder without STATUS kept for inspection" [ -d "$SB/backups/20200201-000000" ]
check "killed: recent folder without MANIFEST kept for inspection" [ -d "$SB/backups/20200202-000000" ]
rm -rf "$SB"

# Older than every complete backup: kept until RETENTION complete backups are
# newer, then pruned (so a pre-marker backup survives until enough complete
# ones replace it).
new_sandbox
old_backups 1                                   # 1 complete, 11 days old
killed_backup 20200011-000000 30                # no STATUS, older than all (by mtime)
killed_backup 20200012-000000 31 no-manifest
export BACKUP_RETENTION=3
run_backup                                      # new + 1 = 2 complete < 3
check "old: 1st run exits 0" [ "$RC" -eq 0 ]
check "old no-STATUS folder kept while complete backups < retention" [ -d "$SB/backups/20200011-000000" ]
check "old folder without MANIFEST kept while complete backups < retention" [ -d "$SB/backups/20200012-000000" ]
# Give the first run's folder its own past name/mtime so the 2nd run (possibly in
# the same second) creates a separate folder.
mv "$(new_dir)" "$SB/backups/20200301-000000"; touch -d "1 day ago" "$SB/backups/20200301-000000"
run_backup                                      # new + 2 = 3 complete: window full
check "old: 2nd run exits 0" [ "$RC" -eq 0 ]
check "old no-STATUS folder pruned once 3 newer complete backups exist" [ ! -d "$SB/backups/20200011-000000" ]
check "old folder without MANIFEST pruned once 3 newer complete backups exist" [ ! -d "$SB/backups/20200012-000000" ]
check "old: first run's backup kept" [ -d "$SB/backups/20200301-000000" ]
check "old: older complete backup kept" [ -d "$SB/backups/20200101-000000" ]
check "old: 3 complete backups remain" [ "$(count_dirs)" -eq 3 ]
rm -rf "$SB"

# --- 7. invalid BACKUP_RETENTION refuses to run -------------------------------
for bad in 0 -1 abc ""; do
  new_sandbox
  old_backups 2
  export BACKUP_RETENTION="$bad"
  [ -z "$bad" ] && unset BACKUP_RETENTION   # empty means "unset" -> default 7
  run_backup
  if [ -z "$bad" ]; then
    check "unset BACKUP_RETENTION uses default and succeeds" [ "$RC" -eq 0 ]
  else
    check "BACKUP_RETENTION='$bad' exits 2" [ "$RC" -eq 2 ]
    check "BACKUP_RETENTION='$bad' creates no backup and prunes nothing" [ "$(count_dirs)" -eq 2 ]
  fi
  rm -rf "$SB"
done

# --- 8. --consistent restarts exactly what it stopped -------------------------
new_sandbox
export FAKE_RUNNING="$ALL_PG donalabs-vaultwarden donalabs-n8n"   # other apps off
run_backup --consistent
check "--consistent exits 0" [ "$RC" -eq 0 ]
check "stopped vaultwarden" grep -qx 'stop donalabs-vaultwarden' "$FAKE_LOG"
check "restarted vaultwarden" grep -qx 'start donalabs-vaultwarden' "$FAKE_LOG"
check "restarted n8n" grep -qx 'start donalabs-n8n' "$FAKE_LOG"
check "did not start containers that were off" bash -c "! grep -qx 'start donalabs-open-webui' '$FAKE_LOG'"
check "restart happens after the volume snapshots" \
  bash -c "[ \$(grep -n '^run ' '$FAKE_LOG' | tail -1 | cut -d: -f1) -lt \$(grep -n '^start ' '$FAKE_LOG' | head -1 | cut -d: -f1) ]"
rm -rf "$SB"

# --- 8b. backups are private to the operator ----------------------------------
# The dumps and tarballs hold what .env's keys protect, so other users of the
# host must not reach them, whatever the umask of the caller (cron, sudo).
mode() { stat -c %a "$1"; }
for um in 022 000; do
  new_sandbox
  # As the real container does: the tarball is written 0644, ignoring our umask.
  sed -i 's#^set -euo pipefail$#set -euo pipefail; umask 022#' "$SB/bin/docker"
  old_umask="$(umask)"; umask "$um"; run_backup; umask "$old_umask"
  D="$(new_dir)"
  check "umask $um: exits 0" [ "$RC" -eq 0 ]
  check "umask $um: backup folder is 0700" [ "$(mode "$D")" = 700 ]
  check "umask $um: the fake tarball is 0644, so only the folder protects it" \
    [ "$(mode "$D/donalabs_vaultwarden_data_vol.tar.gz")" = 644 ]
  check "umask $um: dumps, manifest and env.backup are 0600" \
    [ -z "$(find "$D" -type f ! -name '*_vol.tar.gz' ! -perm 600)" ]
  rm -rf "$SB"
done

# The folder is private from the start, not only once the backup ends.
new_sandbox
sed -i "s#^set -euo pipefail\$#set -euo pipefail; stat -c %a \"$SB\"/backups/2*/ >> \"$SB/modes\" 2>/dev/null || true#" "$SB/bin/docker"
run_backup
check "folder is 0700 on every docker call" [ "$(sort -u "$SB/modes")" = 700 ]
rm -rf "$SB"

# Older backups (0755) are closed too, keeping the mtime retention sorts by.
new_sandbox
old_backups 2
mkdir "$SB/backups/notes" "$SB/elsewhere"
ln -s "$SB/elsewhere" "$SB/backups/20190101-000000"
chmod 755 "$SB/backups"/2020* "$SB/backups/notes" "$SB/elsewhere"
before="$(stat -c '%n %Y' "$SB/backups"/2020*)"
run_backup
check "old backups: exits 0" [ "$RC" -eq 0 ]
check "old backups are now 0700" [ "$(stat -c %a "$SB/backups"/2020* | sort -u)" = 700 ]
check "old backups keep their mtime" [ "$(stat -c '%n %Y' "$SB/backups"/2020*)" = "$before" ]
check "says which one it closed" grep -q 'made backups/20200101-000000 private' <<< "$OUT"
check "a folder that is not a backup is left alone" [ "$(mode "$SB/backups/notes")" = 755 ]
check "a symlink's target is left alone" [ "$(mode "$SB/elsewhere")" = 755 ]
rm -rf "$SB"

# chmod that does nothing (exFAT, some NAS mounts): warn, do not fail.
new_sandbox
old_backups 1
chmod 755 "$SB/backups"/2020*
printf '#!/bin/sh\nexit 0\n' > "$SB/bin/chmod"; chmod +x "$SB/bin/chmod"
run_backup
check "chmod without effect: backup still exits 0" [ "$RC" -eq 0 ]
check "chmod without effect: warns" grep -q '20200101-000000 is accessible to other users' <<< "$OUT"
check "chmod without effect: does not claim it is private" bash -c '! grep -q "made backups/" <<< "$1"' _ "$OUT"
rm -rf "$SB"

# Same without GNU find: BSD/macOS find rejects `-perm /mode`.
new_sandbox
old_backups 1
chmod 755 "$SB/backups"/2020*
cat > "$SB/bin/find" <<EOF
#!/bin/sh
for a in "\$@"; do case "\$a" in /[0-7][0-7][0-7]) echo "find: -perm: \$a: illegal mode string" >&2; exit 1 ;; esac; done
exec "$(command -v find)" "\$@"
EOF
chmod +x "$SB/bin/find"
run_backup
check "BSD find: old backup is closed" [ "$(mode "$SB/backups/20200101-000000")" = 700 ]
check "BSD find: no find errors" bash -c '! grep -q "illegal mode" <<< "$1"' _ "$OUT"
rm -rf "$SB"

# A 0700 folder of another user (a one-off `sudo ./backup.sh`) must not fail
# the later backups, nor stop retention. Mode 000 stands in for "not mine";
# root ignores modes, so as root the backup runs as nobody.
new_sandbox
old_backups 4
export BACKUP_RETENTION=2
chmod 000 "$SB/backups/20200101-000000"   # the newest of the old ones
if [ "$(id -u)" -eq 0 ]; then
  chown -R 65534:65534 "$SB"
  set +e
  OUT="$(PATH="$SB/bin:$PATH" setpriv --reuid 65534 --regid 65534 --clear-groups "$SB/backup.sh" 2>&1)"; RC=$?
  set -e
else
  run_backup
fi
check "unreadable old backup: exits 0" [ "$RC" -eq 0 ]
check "unreadable old backup: reaches the final verdict" grep -q 'backup complete: ' <<< "$OUT"
check "unreadable old backup: warns which one it skips" grep -q 'retention skips backups/20200101-000000' <<< "$OUT"
check "unreadable old backup: is left in place" [ -d "$SB/backups/20200101-000000" ]
check "unreadable old backup: does not use up a retention slot" [ -d "$SB/backups/20200102-000000" ]
check "unreadable old backup: older ones are still pruned" \
  [ -z "$(find "$SB/backups" -maxdepth 1 \( -name '20200103*' -o -name '20200104*' \))" ]
chmod 700 "$SB/backups/20200101-000000"
rm -rf "$SB"

# --- 9. unknown flags are rejected before doing anything ----------------------
new_sandbox
run_backup --consistant
check "typo'd flag exits 2" [ "$RC" -eq 2 ]
check "typo'd flag creates no backup" [ "$(count_dirs)" -eq 0 ]
rm -rf "$SB"

# --- 10. one backup at a time (lock) -----------------------------------------
new_sandbox
old_backups 2
exec 8>>"$SB/backups/.backup.lock"
flock -n 8                     # "another backup" holds the lock
run_backup
check "second backup while one runs exits 3" [ "$RC" -eq 3 ]
check "second backup creates no folder" [ "$(count_dirs)" -eq 2 ]
check "second backup touches no container" bash -c '! grep -qE "^(ps|exec|run|stop|volume)( |$)" "$1"' _ "$FAKE_LOG"
check "second backup says another one is running" grep -q 'another backup is already running' <<< "$OUT"
exec 8>&-                      # the other backup ends
run_backup
check "after the lock is released the backup runs (exit 0)" [ "$RC" -eq 0 ]
run_backup
check "a leftover lock file does not block the next backup" [ "$RC" -eq 0 ]
# A holder that takes the lock and then becomes `sleep` (same pid), so kill -9
# ends the only process with the file open.
bash -c 'exec 9>>"$1"; flock -n 9 || exit 1; exec sleep 30' _ "$SB/backups/.backup.lock" & HOLDER=$!
for _ in $(seq 50); do [ "$(ps -o comm= -p "$HOLDER" 2>/dev/null)" = sleep ] && break; sleep 0.1; done
run_backup
check "backup while a live process holds the lock exits 3" [ "$RC" -eq 3 ]
kill -9 "$HOLDER" 2>/dev/null || true; wait "$HOLDER" 2>/dev/null || true
run_backup
check "a lock held by a process killed with -9 does not block" [ "$RC" -eq 0 ]
check "the lock file is not mistaken for a backup folder by retention" [ -f "$SB/backups/.backup.lock" ]
rm -rf "$SB"

# --- 11. the lock works across users (root's cron job + a user's manual run) ----
# Created 0644 even under umask 077 (what backup-cron.sh run uses), so another
# user can open it; a lock file it cannot write is opened read-only and still
# locks (as root, -w is always true, so the read-only path runs only in CI).
new_sandbox
set +e; OUT="$(cd "$SB" && umask 077 && PATH="$SB/bin:$PATH" ./backup.sh 2>&1)"; RC=$?; set -e
check "backup under umask 077 exits 0" [ "$RC" -eq 0 ]
check "lock file is 0644 even under umask 077" [ "$(stat -c %a "$SB/backups/.backup.lock")" = 644 ]
chmod 444 "$SB/backups/.backup.lock"   # as if another user owned it
run_backup
check "read-only lock file: backup still runs (exit 0)" [ "$RC" -eq 0 ]
check "read-only lock file: no 'cannot open' warning" bash -c '! grep -q "cannot open backups/.backup.lock" <<< "$1"' _ "$OUT"
exec 8<"$SB/backups/.backup.lock"
flock -n 8                     # held through a read-only fd, as the other user would
run_backup
check "lock held via a read-only fd blocks a second backup (exit 3)" [ "$RC" -eq 3 ]
exec 8<&-
rm -rf "$SB"

# --- --only open-webui: a copy of one service is never taken for a full backup ----
new_sandbox
old_backups 7
for i in 1 2 3; do
  mkdir -p "$SB/backups/20210101-00000$i"
  printf 'old\nscope open-webui\nSTATUS: COMPLETE\n' > "$SB/backups/20210101-00000$i/MANIFEST.txt"
  touch -d "$((9 - i)) days ago" "$SB/backups/20210101-00000$i"
done
run_backup --consistent --only open-webui
D="$(find "$SB/backups" -mindepth 1 -maxdepth 1 -type d ! -name '202[01]0*' | head -1)"
check "--only open-webui exits 0" [ "$RC" -eq 0 ]
check "--only: just Open WebUI's volume" [ "$(cd "$D" && ls ./*.gz)" = "./donalabs_open_webui_data_vol.tar.gz" ]
check "--only: manifest has scope, mode and STATUS" [ "$(grep -cxE 'scope open-webui|mode consistent|STATUS: COMPLETE' "$D/MANIFEST.txt")" -eq 3 ]
check "--only: stops only Open WebUI" [ "$(grep '^stop' "$FAKE_LOG")" = "stop donalabs-open-webui" ]
check "--only: prunes its own oldest copy (keeps 3)" [ ! -d "$SB/backups/20210101-000001" ]
check "--only: every full backup kept" [ "$(find "$SB/backups" -name '2020*' -type d | wc -l | tr -d ' ')" -eq 7 ]
run_backup
check "a full backup prunes only full ones" [ "$(find "$SB/backups" -name '20210101*' -type d | wc -l | tr -d ' ')" -eq 2 ]
check "a full backup still keeps 7 full ones" [ "$(find "$SB/backups" -name '2020*' -type d | wc -l | tr -d ' ')" -eq 6 ]
rm -rf "$SB"

new_sandbox
run_backup --only n8n
check "--only with another service is a usage error" bash -c '[ "$1" -eq 2 ] && [ "$2" -eq 0 ]' _ "$RC" "$(count_dirs)"
OPENWEBUI_BACKUP_RETENTION=0 run_backup --only open-webui
check "OPENWEBUI_BACKUP_RETENTION=0 is refused" bash -c '[ "$1" -eq 2 ] && [ "$2" -eq 0 ]' _ "$RC" "$(count_dirs)"
rm -rf "$SB"

echo
echo "backup.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
