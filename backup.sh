#!/usr/bin/env bash
# =============================================================================
# DonaLabs — backup
#
#   ./backup.sh                  back up all databases + data volumes + .env
#   ./backup.sh --consistent     stop app containers during volume snapshots for
#                                crash-consistent copies (brief downtime)
#   ./backup.sh --allow-partial  accept skipped components (a container that is
#                                not running, a volume that does not exist), e.g.
#                                when you deliberately run only a subset of the
#                                stack. Real failures (pg_dump/tar errors) still
#                                fail the backup.
#   ./backup.sh --consistent --only open-webui
#                                back up only Open WebUI's volume (+ .env),
#                                stopping only its container (update.sh does this
#                                before it touches Open WebUI)
#
# Output: backups/<timestamp>/ containing:
#   *_pg.sql.gz     logical Postgres dumps (Cal.com, Plausible, Penpot, n8n)
#   *_vol.tar.gz    tarballs of named data volumes (Vaultwarden, Open WebUI,
#                   n8n, Penpot assets, Plausible app data, ClickHouse events)
#   env.backup      a copy of .env (SECRETS — keep this backup private!)
#   MANIFEST.txt    what was captured, ending in "STATUS: COMPLETE" or
#                   "STATUS: INCOMPLETE"
# Every backup folder is private to the user who runs this (mode 0700): the
# dumps and tarballs are as sensitive as the live data.
#
# Exit status: 0 when the backup is complete, 1 when it is INCOMPLETE (anything
# skipped or failed), so cron mail / update.sh notice it, 2 for a usage error, 3
# when another backup of this checkout is still running (nothing is touched: two
# at once would share a timestamped folder or let one prune while the other is
# still writing; needs flock, from util-linux). An incomplete backup is
# kept for inspection but NEVER triggers retention: old backups are pruned only
# after a complete one, so a stopped stack cannot rotate good backups away.
#
# Old backups are pruned per kind, and pruning one kind never deletes the other:
# full ones beyond BACKUP_RETENTION (default 7), --only open-webui ones beyond
# OPENWEBUI_BACKUP_RETENTION (default 3). Both are integers >= 1.
# Restore with: ./scripts/restore.sh backups/<timestamp>
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/scripts/lib.sh"

usage() { sed -n '4,16p' "$0" | sed 's/^# \{0,1\}//'; }

CONSISTENT=0
ALLOW_PARTIAL=0
ONLY=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --consistent)    CONSISTENT=1 ;;
    --allow-partial) ALLOW_PARTIAL=1 ;;
    --only)
      [ "${2:-}" = "open-webui" ] || { err "--only supports: open-webui"; usage >&2; exit 2; }
      ONLY="$2"; shift ;;
    -h|--help)       usage; exit 0 ;;
    *) err "unknown option: $1"; usage >&2; exit 2 ;;
  esac
  shift
done

require_docker
load_env

# Validate retention BEFORE touching anything: 0, negatives or text would make the
# prune step delete every backup, including the one just taken.
RETENTION_VAR=BACKUP_RETENTION RETENTION="${BACKUP_RETENTION:-7}"
if [ "$ONLY" = "open-webui" ]; then
  RETENTION_VAR=OPENWEBUI_BACKUP_RETENTION RETENTION="${OPENWEBUI_BACKUP_RETENTION:-3}"
  # Scope to Open WebUI: no Postgres dumps, one volume, one container stopped.
  PG_DATABASES=()
  DATA_VOLUMES=(donalabs_open_webui_data)
fi
if ! [[ "$RETENTION" =~ ^[0-9]+$ ]] || [ "$RETENTION" -lt 1 ]; then
  err "${RETENTION_VAR} must be an integer >= 1 (got '${RETENTION}')"
  exit 2
fi

# One backup at a time (cron, a manual run, update.sh). The lock lives on fd 9 and
# is released when this process and its children exit, even after kill -9, so a
# leftover lock file never blocks the next run.
# The file is created 0644 whatever the umask, and opened read-only when it is
# not writable (flock needs no write access): root's cron job (umask 077) and a
# user's manual run or update.sh must both be able to take the same lock.
mkdir -p "${DONALABS_ROOT}/backups"
LOCK_FILE="${DONALABS_ROOT}/backups/.backup.lock"
if command -v flock >/dev/null 2>&1; then
  [ -e "$LOCK_FILE" ] || ( umask 022; : >> "$LOCK_FILE" ) 2>/dev/null || true
  lock_fd=0
  if [ -w "$LOCK_FILE" ]; then exec 9>>"$LOCK_FILE"; lock_fd=1
  elif [ -r "$LOCK_FILE" ]; then exec 9<"$LOCK_FILE"; lock_fd=1
  fi
  if [ "$lock_fd" -eq 0 ]; then
    warn "cannot open backups/.backup.lock (owner/mode?): running without the one-backup-at-a-time lock"
  elif ! flock -n 9; then
    err "another backup is already running (lock: backups/.backup.lock); not starting a second one"
    exit 3
  fi
else
  warn "flock not found (util-linux): cannot stop two backups from running at once"
fi

STAMP="$(date -u +%Y%m%d-%H%M%S)"
DEST="${DONALABS_ROOT}/backups/${STAMP}"
# Two backups in the same second (update.sh takes a full one and then Open
# WebUI's) must not share a folder.
while [ -e "$DEST" ]; do
  sleep 1
  STAMP="$(date -u +%Y%m%d-%H%M%S)"
  DEST="${DONALABS_ROOT}/backups/${STAMP}"
done
umask 077   # nothing below is ever readable by other users, not even briefly
mkdir -p "$DEST"
MANIFEST="${DEST}/MANIFEST.txt"
echo "DonaLabs backup ${STAMP} (UTC)" > "$MANIFEST"
# Read back by backup_scope (scripts/lib.sh): a scoped backup is never taken for
# a full one, by retention here or by `backup-seal.sh seal --latest`.
[ -z "$ONLY" ] || echo "scope $ONLY" >> "$MANIFEST"

info "backup destination: backups/${STAMP}"

# The folder's own mode is what protects the volume tarballs: the container
# writes them as root with 0644, and a non-root operator cannot chmod them.
# Backups taken before folders were private (0755) are closed here too; chmod
# leaves the mtime, which retention sorts by, alone. Never fatal: a filesystem
# without Unix modes (exFAT, some NAS mounts) must not stop the backup.
open_to_others() {  # any group/other bit; spelled out because `-perm /077` is GNU only
  [ -n "$(find "$1" -prune \( -perm -040 -o -perm -020 -o -perm -010 \
                            -o -perm -004 -o -perm -002 -o -perm -001 \))" ]
}
for d in "${DONALABS_ROOT}/backups"/[0-9]*-[0-9]*/; do
  d="${d%/}"
  if [ ! -d "$d" ] || [ -L "$d" ]; then continue; fi
  open_to_others "$d" || continue
  chmod go-rwx "$d" 2>/dev/null || true
  if open_to_others "$d"; then
    warn "backups/$(basename "$d") is accessible to other users of this host and could not be made private"
  else
    info "made backups/$(basename "$d") private (0700)"
  fi
done

FAILED=()   # hard errors: always make the backup incomplete
SKIPPED=()  # missing components: incomplete unless --allow-partial

# Snapshot running containers once. Piping `docker ps` straight into `grep -q`
# under pipefail can report "not running" when grep exits early (SIGPIPE).
RUNNING="$(docker ps --format '{{.Names}}')"
is_running() { grep -qx -- "$1" <<< "$RUNNING"; }

# --- 1. Postgres logical dumps ----------------------------------------------
for entry in "${PG_DATABASES[@]+"${PG_DATABASES[@]}"}"; do
  IFS=: read -r container uvar dvar <<< "$entry"
  user="${!uvar:-}"; db="${!dvar:-}"
  if is_running "$container"; then
    out="${DEST}/${container}_pg.sql.gz"
    if docker exec "$container" pg_dump -U "$user" -d "$db" 2>/dev/null | gzip > "$out"; then
      ok "pg_dump $container ($db) -> $(basename "$out") ($(du -h "$out" | cut -f1))"
      echo "pg   $container db=$db -> $(basename "$out")" >> "$MANIFEST"
    else
      err "pg_dump failed for $container"; rm -f "$out"
      FAILED+=("pg_dump $container")
      echo "FAIL pg   $container" >> "$MANIFEST"
    fi
  else
    warn "skip $container (not running)"
    SKIPPED+=("pg $container (not running)")
    echo "SKIP pg   $container (not running)" >> "$MANIFEST"
  fi
done

# --- 2. Named data volume snapshots -----------------------------------------
# app containers that write to the volumes we tar (for --consistent mode)
STOP_FOR_CONSISTENCY=(donalabs-vaultwarden donalabs-open-webui donalabs-n8n donalabs-plausible donalabs-penpot-backend)
[ "$ONLY" != "open-webui" ] || STOP_FOR_CONSISTENCY=(donalabs-open-webui)
STOPPED=()
restart_stopped() {
  [ "${#STOPPED[@]}" -gt 0 ] || return 0
  info "restarting app containers..."
  for c in "${STOPPED[@]}"; do docker start "$c" >/dev/null 2>&1 || warn "could not restart $c"; done
  STOPPED=()
}
# Whatever happens below (error, Ctrl-C), never leave the apps stopped.
trap restart_stopped EXIT

if [ "$CONSISTENT" -eq 1 ]; then
  info "consistent mode: stopping app containers during snapshot..."
  all_stopped=1
  for c in "${STOP_FOR_CONSISTENCY[@]}"; do
    # only restart what we actually stopped (don't start something that was off)
    is_running "$c" || continue
    if docker stop "$c" >/dev/null 2>&1; then STOPPED+=("$c")
    else all_stopped=0; warn "could not stop $c: its data may be copied mid-write"
    fi
  done
  # update.sh needs this line before it updates Open WebUI (SQLite), so it is
  # written only when every writer really stopped.
  [ "$all_stopped" -eq 0 ] || echo "mode consistent" >> "$MANIFEST"
fi

for vol in "${DATA_VOLUMES[@]}"; do
  if docker volume inspect "$vol" >/dev/null 2>&1; then
    out="${DEST}/${vol}_vol.tar.gz"
    if docker run --rm -v "${vol}:/src:ro" -v "${DEST}:/backup" alpine:3.21 \
         sh -c "tar czf /backup/$(basename "$out") -C /src ."; then
      ok "volume $vol -> $(basename "$out") ($(du -h "$out" | cut -f1))"
      echo "vol  $vol -> $(basename "$out")" >> "$MANIFEST"
    else
      err "tar failed for volume $vol"; rm -f "$out"
      FAILED+=("tar $vol")
      echo "FAIL vol  $vol" >> "$MANIFEST"
    fi
  else
    warn "skip volume $vol (does not exist)"
    SKIPPED+=("vol $vol (does not exist)")
    echo "SKIP vol  $vol (does not exist)" >> "$MANIFEST"
  fi
done

restart_stopped

# --- 3. .env (contains encryption keys needed to decrypt restored data) ------
cp "${DONALABS_ROOT}/.env" "${DEST}/env.backup"
chmod 600 "${DEST}/env.backup"
echo "env  .env -> env.backup (SENSITIVE)" >> "$MANIFEST"
ok ".env copied to env.backup (keep this backup private)"

# --- 4. Verdict ---------------------------------------------------------------
complete=1
[ "${#FAILED[@]}" -eq 0 ] || complete=0
if [ "${#SKIPPED[@]}" -gt 0 ] && [ "$ALLOW_PARTIAL" -eq 0 ]; then complete=0; fi

if [ "$complete" -eq 0 ]; then
  echo "STATUS: INCOMPLETE" >> "$MANIFEST"
  echo
  for f in "${FAILED[@]+"${FAILED[@]}"}"; do err "failed:  $f"; done
  for s in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do err "skipped: $s"; done
  err "backup INCOMPLETE: backups/${STAMP} kept for inspection; old backups NOT pruned."
  [ "${#FAILED[@]}" -gt 0 ] || err "if running only part of the stack is intentional, re-run with --allow-partial"
  exit 1
fi

echo "STATUS: COMPLETE" >> "$MANIFEST"

# --- 5. Retention (only after a complete backup) ------------------------------
# Keep the newest RETENTION backups that backup_is_complete (scripts/lib.sh)
# accepts: the same rule restore.sh uses, so a backup counted as good here is
# one restore.sh will restore. A folder with no MANIFEST.txt, no STATUS line (a
# backup killed mid-run, or one from before the marker existed) or a STATUS other
# than COMPLETE is not good. Such folders newer than the oldest kept good one
# stay for inspection; older ones are pruned.
# A folder this user cannot enter (0700 and made by another one, e.g. a one-off
# `sudo ./backup.sh`) can be neither judged nor deleted: it is left alone, does
# not count as kept, and must not fail a backup that is already complete.
# Only backups of this run's kind (full, or --only open-webui) are looked at.
kept=0
while IFS= read -r d; do
  [ -n "$d" ] || continue
  if ! abs="$(cd "$d" 2>/dev/null && pwd)"; then
    warn "retention skips backups/$(basename "$d"): $(id -un) cannot open it (made by another user, e.g. with sudo?)"
    continue
  fi
  d="$abs"
  [ "$(backup_scope "$d")" = "$ONLY" ] || continue
  if [ "$d" = "$DEST" ]; then kept=$((kept+1)); continue; fi  # never prune this run
  if backup_is_complete "$d" && [ "$kept" -lt "$RETENTION" ]; then
    kept=$((kept+1)); continue
  fi
  [ "$kept" -ge "$RETENTION" ] || continue  # incomplete but still within the window
  rm -rf "$d" && info "pruned old ${ONLY:+$ONLY }backup $(basename "$d")"
done < <(ls -1dt "${DONALABS_ROOT}/backups"/*/ 2>/dev/null)

echo
ok "backup complete: backups/${STAMP} ($(du -sh "$DEST" | cut -f1))"
