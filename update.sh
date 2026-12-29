#!/usr/bin/env bash
# =============================================================================
# DonaLabs — update services to the image tags currently pinned in .env
#
#   ./update.sh                update everything (backup first, then pull + recreate)
#   ./update.sh n8n            update only the named service(s)
#   ./update.sh --no-backup    skip the pre-update backup (Open WebUI still needs
#                              one newer than OPENWEBUI_BACKUP_MAX_AGE_MIN)
#
# To upgrade a service, bump its *_IMAGE_TAG in .env, then run this script.
# Always review each project's release notes before a major version bump.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/scripts/lib.sh"

require_docker
load_env
require_generated_secrets
ensure_network
warn_if_exposed

DO_BACKUP=1
if [ "${1:-}" = "--no-backup" ]; then DO_BACKUP=0; shift; fi

# --- Open WebUI guard ---------------------------------------------------------
# Open WebUI releases (e.g. 0.12.3) can migrate its SQLite database for good, so
# updating it REQUIRES a pinned tag and a fresh copy of its volume, taken with its
# container stopped. Nothing is pulled until both are there.
OWUI_VOL="donalabs_open_webui_data"
OWUI_MAX_AGE_MIN="${OPENWEBUI_BACKUP_MAX_AGE_MIN:-60}"
OWUI=0        # this run updates Open WebUI
OWUI_ONLY=0   # ... and nothing else
[ "$#" -gt 0 ] || OWUI=1
for s in "$@"; do [ "$s" != "open-webui" ] || OWUI=1; done
[ "$OWUI" -eq 0 ] || [ "$#" -ne 1 ] || OWUI_ONLY=1

if [ "$OWUI" -eq 1 ]; then
  if ! [[ "${OPENWEBUI_IMAGE_TAG:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]]; then
    err "OPENWEBUI_IMAGE_TAG must be an explicit version vX.Y.Z (e.g. v0.10.2), got '${OPENWEBUI_IMAGE_TAG:-<empty>}'"
    exit 1
  fi
  if ! [[ "$OWUI_MAX_AGE_MIN" =~ ^[0-9]+$ ]] || [ "$OWUI_MAX_AGE_MIN" -lt 1 ]; then
    err "OPENWEBUI_BACKUP_MAX_AGE_MIN must be an integer >= 1 (got '${OWUI_MAX_AGE_MIN}')"
    exit 1
  fi
  if ! VOLS="$(docker volume ls -q)"; then
    err "cannot list the Docker volumes: not updating Open WebUI without knowing if it has data"
    exit 1
  fi
  if ! grep -qx -- "$OWUI_VOL" <<< "$VOLS"; then
    info "Open WebUI has no data volume yet (fresh install): no backup of it needed"
    OWUI=0
  fi
fi

# fresh_openwebui_backup: prints the newest backup that can really undo a
# migration: complete, recent, taken with the containers stopped (so the database
# is not copied mid-write) and with a readable copy of Open WebUI's volume.
fresh_openwebui_backup() {
  local d
  while IFS= read -r d; do
    d="${d%/}"
    backup_is_complete "$d" || continue
    [ -n "$(find "$d/MANIFEST.txt" -mmin "-${OWUI_MAX_AGE_MIN}" 2>/dev/null)" ] || continue
    grep -qx "mode consistent" "$d/MANIFEST.txt" || continue
    grep -q "^vol  ${OWUI_VOL} " "$d/MANIFEST.txt" || continue
    tar tzf "$d/${OWUI_VOL}_vol.tar.gz" >/dev/null 2>&1 || continue
    printf '%s\n' "$d"; return 0
  done < <(ls -1dt "${DONALABS_ROOT}/backups"/*/ 2>/dev/null)
  return 1
}

# run_backup [backup.sh options]: takes a backup and returns its exit status,
# except when another backup holds the lock: then the update stops here.
run_backup() {
  local rc=0
  "${DONALABS_ROOT}/backup.sh" "$@" || rc=$?
  if [ "$rc" -eq 3 ]; then
    # Another backup (e.g. the cron job) holds the lock. Updating now would mean
    # no pre-update backup of our own AND recreating containers in the middle of
    # that backup's pg_dump/tar, which would leave it INCOMPLETE too.
    err "another backup is running (backups/.backup.lock): not updating while it runs"
    err "re-run ./update.sh when it has finished, or use --no-backup to skip the backup"
    exit 1
  fi
  return "$rc"
}

if [ "$DO_BACKUP" -eq 1 ]; then
  if [ "$OWUI_ONLY" -eq 0 ] || [ "$OWUI" -eq 0 ]; then
    info "taking a safety backup before updating..."
    run_backup || warn "backup failed — continuing (use --no-backup to skip intentionally)"
  fi
  if [ "$OWUI" -eq 1 ]; then
    info "taking a consistent backup of Open WebUI (stops only its container for a moment)..."
    run_backup --consistent --only open-webui || {
      err "the backup of Open WebUI failed: not updating (its database migrations cannot be undone)"
      exit 1
    }
  fi
fi

if [ "$OWUI" -eq 1 ]; then
  if ! B="$(fresh_openwebui_backup)"; then
    err "no consistent Open WebUI backup newer than ${OWUI_MAX_AGE_MIN} min in backups/: nothing was updated"
    err "run ./backup.sh --consistent --only open-webui first, or name only the other services"
    exit 1
  fi
  ok "Open WebUI backup verified: backups/$(basename "$B") (rollback: services/open-webui/README.md)"
fi

info "pulling images..."
dc pull "$@"

info "recreating containers with the new images..."
dc up -d "$@"

info "pruning dangling images..."
docker image prune -f >/dev/null 2>&1 || true

ok "update complete. Verify with: ./scripts/health.sh"
