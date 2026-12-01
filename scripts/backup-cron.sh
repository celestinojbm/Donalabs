#!/usr/bin/env bash
# =============================================================================
# DonaLabs — schedule ./backup.sh with cron
#
#   ./scripts/backup-cron.sh install [--schedule "EXPR"] [--consistent] [--allow-partial]
#        add this checkout's job to the crontab of the user running it, or
#        replace it. EXPR: 5 cron fields or @daily/@weekly/...; default
#        "0 3 * * *" (03:00 every day, in the host's local time). The flags are
#        passed to backup.sh.
#   ./scripts/backup-cron.sh remove
#        delete this checkout's job (other crontab lines are kept)
#   ./scripts/backup-cron.sh status [--max-age HOURS]
#        show the job and how the last scheduled run ended
#   ./scripts/backup-cron.sh run [backup.sh options]
#        what cron calls: runs backup.sh, appends its output to
#        backups/backup.log and records the result. Prints nothing when the
#        backup is complete, one line on stderr when it is not (cron mails that).
#
# status exits 0 when the job is installed and its last run was complete (or
# it has not run yet), 1 when it is not installed, the last run failed or, with
# --max-age, the last complete run is older than HOURS (or there is none).
# Usage errors exit 2.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

usage() { sed -n '4,22p' "$0" | sed 's/^# \{0,1\}//'; }

BACKUPS_DIR="${DONALABS_ROOT}/backups"
LOG_FILE="${BACKUPS_DIR}/backup.log"
LAST_FILE="${BACKUPS_DIR}/.cron-last-run"
SELF="${DONALABS_ROOT}/scripts/backup-cron.sh"
DEFAULT_SCHEDULE="0 3 * * *"
# The markers carry the checkout path, so two checkouts on one host each manage
# their own job and never remove or replace the other's.
BEGIN_MARK="# >>> donalabs backup: ${DONALABS_ROOT} (managed by scripts/backup-cron.sh) >>>"
END_MARK="# <<< donalabs backup: ${DONALABS_ROOT} <<<"
# cron runs jobs with PATH=/usr/bin:/bin; docker can live elsewhere.
STD_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

TMP_FILES=()
cleanup() { [ "${#TMP_FILES[@]}" -eq 0 ] || rm -f "${TMP_FILES[@]}"; }
trap cleanup EXIT
# new_tmp VAR...: a fresh temp file per name, removed on exit. (Not $(new_tmp):
# the subshell would lose the TMP_FILES entry.)
new_tmp() {
  local v
  for v in "$@"; do printf -v "$v" '%s' "$(mktemp)"; TMP_FILES+=("${!v}"); done
}

require_crontab() {
  command -v crontab >/dev/null 2>&1 && return 0
  err "crontab not found: install cron first (Debian/Ubuntu: sudo apt install cron)"
  exit 1
}

# Current crontab into the file $1. An empty crontab ("no crontab for <user>")
# is fine; any other failure stops the script, because writing a crontab we
# could not read would wipe the user's other jobs.
read_crontab() {
  local out="$1" errf rc=0
  new_tmp errf
  crontab -l > "$out" 2> "$errf" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  if grep -qi 'no crontab for' "$errf"; then : > "$out"; return 0; fi
  err "cannot read the current crontab (crontab -l exited ${rc}): $(tr '\n' ' ' < "$errf")"
  err "nothing was changed"
  exit 1
}

# Copy crontab $1 to $2 without this checkout's block; the block's lines go to
# $3. Refuses (exit 1) if the markers do not pair up: someone edited them by
# hand, and guessing where the block ends could delete their lines.
split_crontab() {
  local rc=0
  B="$BEGIN_MARK" E="$END_MARK" awk -v blockfile="$3" '
    BEGIN { b = ENVIRON["B"]; e = ENVIRON["E"] }
    $0 == b { if (inb) bad = 1; inb = 1; next }
    $0 == e { if (!inb) bad = 1; inb = 0; next }
    inb     { print > blockfile; next }
            { print }
    END     { if (inb || bad) exit 3 }
  ' "$1" > "$2" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  err "the crontab has an unpaired DonaLabs marker for ${DONALABS_ROOT}; fix it with 'crontab -e'"
  err "nothing was changed"
  exit 1
}

write_crontab() {
  if ! crontab "$1"; then
    err "crontab refused the new table; nothing was changed"
    exit 1
  fi
}

# cron hands the command to /bin/sh and turns every % into a newline, so a path
# is only safe inside single quotes if it has no ', % or newline.
safe_path() {
  case "$1" in
    *"'"*|*%*|*$'\n'*) return 1 ;;
  esac
}

valid_schedule() {
  local s="$1" f fields=()
  case "$s" in
    @reboot) return 1 ;;   # not a backup schedule (and cron may start it before Docker)
    @hourly|@daily|@midnight|@weekly|@monthly|@yearly|@annually) return 0 ;;
  esac
  case "$s" in *$'\n'*|*%*) return 1 ;; esac
  read -r -a fields <<< "$s"   # no globbing: "*" stays "*"
  [ "${#fields[@]}" -eq 5 ] || return 1
  for f in "${fields[@]}"; do
    [[ "$f" =~ ^[0-9A-Za-z*,/-]+$ ]] || return 1
  done
}

cmd_install() {
  local schedule="$DEFAULT_SCHEDULE" args="" docker_bin docker_dir
  while [ $# -gt 0 ]; do
    case "$1" in
      --schedule)
        [ $# -ge 2 ] || { err "--schedule needs a value"; exit 2; }
        schedule="$2"; shift 2 ;;
      --schedule=*) schedule="${1#--schedule=}"; shift ;;
      --consistent|--allow-partial) args="${args} $1"; shift ;;
      *) err "unknown option for install: $1"; usage >&2; exit 2 ;;
    esac
  done
  # Collapse runs of whitespace so the crontab line is predictable.
  schedule="$(printf '%s' "$schedule" | tr -s ' \t' '  ' | sed 's/^ //; s/ $//')"
  if ! valid_schedule "$schedule"; then
    err "invalid schedule '${schedule}': use 5 cron fields (e.g. \"0 3 * * *\") or @daily/@weekly/@monthly"
    exit 2
  fi

  if ! safe_path "$DONALABS_ROOT"; then
    err "the checkout path contains ', % or a newline, which cron cannot run: ${DONALABS_ROOT}"
    exit 1
  fi
  require_crontab
  require_env   # without .env every scheduled backup would fail
  docker_bin="$(command -v docker || true)"
  [ -n "$docker_bin" ] || { err "docker is not installed"; exit 1; }
  if ! docker info >/dev/null 2>&1; then
    err "this user ($(id -un)) cannot reach the Docker daemon, so every scheduled backup would fail"
    err "install the job as a user that can run 'docker info' (root or a member of the docker group)"
    exit 1
  fi
  docker_dir="$(dirname "$docker_bin")"
  safe_path "$docker_dir" || { err "the docker path contains ', % or a newline: ${docker_dir}"; exit 1; }
  command -v flock >/dev/null 2>&1 \
    || warn "flock not found (util-linux): backup.sh cannot stop two backups from running at once"

  # cron does not inherit this shell's environment: the daemon `docker info`
  # just reached through DOCKER_HOST/DOCKER_CONTEXT (rootless Docker, a context)
  # must be named in the line, or every scheduled run talks to the default socket.
  local envs="PATH='${docker_dir}:${STD_PATH}'" v
  for v in DOCKER_HOST DOCKER_CONTEXT; do
    [ -n "${!v:-}" ] || continue
    safe_path "${!v}" || { err "${v} contains ', % or a newline, which cron cannot pass: ${!v}"; exit 1; }
    envs="${envs} ${v}='${!v}'"
  done
  local line="${schedule} ${envs} '${SELF}' run${args}"
  local cur rest old new
  new_tmp cur rest old new
  read_crontab "$cur"
  split_crontab "$cur" "$rest" "$old"
  if [ "$(cat "$old")" = "$line" ]; then
    ok "already installed, unchanged: ${line}"
    return 0
  fi
  { cat "$rest"; printf '%s\n%s\n%s\n' "$BEGIN_MARK" "$line" "$END_MARK"; } > "$new"
  write_crontab "$new"
  if [ -s "$old" ]; then ok "backup job updated"; else ok "backup job installed"; fi
  info "crontab line: ${line}"
  info "times are the host's local time ($(date +%Z)); backup folders are named in UTC"
  info "output goes to backups/backup.log; check with: ./scripts/backup-cron.sh status"
  warn_no_cron_daemon
}

cmd_remove() {
  [ $# -eq 0 ] || { err "remove takes no options"; exit 2; }
  require_crontab
  local cur rest old
  new_tmp cur rest old
  read_crontab "$cur"
  split_crontab "$cur" "$rest" "$old"
  if ! grep -qxF -- "$BEGIN_MARK" "$cur"; then
    ok "no backup job for ${DONALABS_ROOT}; nothing to remove"
    return 0
  fi
  write_crontab "$rest"
  ok "backup job removed (backups/ and backup.log are kept)"
}

warn_no_cron_daemon() {
  command -v pgrep >/dev/null 2>&1 || return 0
  pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1 \
    || warn "no cron daemon (cron/crond) is running: the job will not run until it is started"
}

cmd_status() {
  local max_age=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --max-age)
        [ $# -ge 2 ] || { err "--max-age needs a value"; exit 2; }
        max_age="$2"; shift 2 ;;
      --max-age=*) max_age="${1#--max-age=}"; shift ;;
      *) err "unknown option for status: $1"; usage >&2; exit 2 ;;
    esac
  done
  if [ -n "$max_age" ] && { ! [[ "$max_age" =~ ^[0-9]+$ ]] || [ "$max_age" -lt 1 ]; }; then
    err "--max-age must be a whole number of hours >= 1 (got '${max_age}')"
    exit 2
  fi

  local healthy=1
  require_crontab
  local cur rest block
  new_tmp cur rest block
  read_crontab "$cur"
  split_crontab "$cur" "$rest" "$block"
  if grep -qxF -- "$BEGIN_MARK" "$cur"; then
    ok "backup job installed: $(cat "$block")"
    warn_no_cron_daemon
  else
    err "no backup job for ${DONALABS_ROOT} (install: ./scripts/backup-cron.sh install)"
    healthy=0
  fi

  local epoch="" rc="" ok_epoch="" now age
  if [ -f "$LAST_FILE" ]; then
    read -r epoch rc ok_epoch < "$LAST_FILE" || true
    if ! [[ "$epoch" =~ ^[0-9]+$ && "$rc" =~ ^[0-9]+$ && "${ok_epoch:-0}" =~ ^[0-9]+$ ]]; then
      err "cannot read ${LAST_FILE#"${DONALABS_ROOT}/"}; check backups/backup.log"
      exit 1
    fi
  fi
  now="$(date +%s)"
  if [ -z "$epoch" ]; then
    info "no scheduled run recorded yet"
  else
    age=$(( (now - epoch) / 3600 ))
    case "$rc" in
      0) ok "last scheduled run: $(fmt_time "$epoch") (${age} h ago): backup complete" ;;
      3) err "last scheduled run: $(fmt_time "$epoch") (${age} h ago): skipped, another backup was running"; healthy=0 ;;
      *) err "last scheduled run: $(fmt_time "$epoch") (${age} h ago): FAILED (backup.sh exit ${rc}); see backups/backup.log"; healthy=0 ;;
    esac
  fi
  if [ -n "$max_age" ]; then
    if [ -z "$ok_epoch" ] || [ "$ok_epoch" -eq 0 ]; then
      err "no complete scheduled backup recorded (--max-age ${max_age})"; healthy=0
    elif [ $(( now - ok_epoch )) -gt $(( max_age * 3600 )) ]; then
      err "last complete scheduled backup is older than ${max_age} h: $(fmt_time "$ok_epoch")"; healthy=0
    fi
  fi
  [ "$healthy" -eq 1 ]
}

fmt_time() { date -d "@$1" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M %Z'; }

cmd_run() {
  mkdir -p "$BACKUPS_DIR"
  local rc=0 prev_ok=0 now tmp
  # Only the log is made private. backup.sh keeps the caller's umask, exactly as
  # in a manual run: under umask 077 root's scheduled backups would be 0700
  # folders, and a user's later ./backup.sh (or update.sh) would fail in
  # retention, unable to enter them. (mktemp below already creates 0600.)
  ( umask 077; : >> "$LOG_FILE" )
  printf '===== %s scheduled backup: backup.sh %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
  "${DONALABS_ROOT}/backup.sh" "$@" < /dev/null >> "$LOG_FILE" 2>&1 || rc=$?
  printf '===== exit %s\n' "$rc" >> "$LOG_FILE"

  # "<time of this run> <exit code> <time of the last complete run>", replaced
  # atomically so status never reads half a line.
  if [ -f "$LAST_FILE" ]; then
    read -r _ _ prev_ok < "$LAST_FILE" 2>/dev/null || true
    [[ "${prev_ok:-}" =~ ^[0-9]+$ ]] || prev_ok=0
  fi
  now="$(date +%s)"
  [ "$rc" -eq 0 ] && prev_ok="$now"
  tmp="$(mktemp "${LAST_FILE}.XXXXXX")"
  printf '%s %s %s\n' "$now" "$rc" "$prev_ok" > "$tmp"
  mv -f "$tmp" "$LAST_FILE"

  if [ "$rc" -ne 0 ]; then
    err "DonaLabs scheduled backup FAILED (backup.sh exit ${rc}) in ${DONALABS_ROOT}; see backups/backup.log"
  fi
  return "$rc"
}

case "${1:-}" in
  install) shift; cmd_install "$@" ;;
  remove)  shift; cmd_remove "$@" ;;
  status)  shift; cmd_status "$@" ;;
  run)     shift; cmd_run "$@" ;;
  -h|--help) usage ;;
  "") usage >&2; exit 2 ;;
  *) err "unknown command: $1"; usage >&2; exit 2 ;;
esac
