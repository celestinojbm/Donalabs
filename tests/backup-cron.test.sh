#!/usr/bin/env bash
# Tests for scripts/backup-cron.sh: what install/remove do to the crontab (and
# never do to the user's other lines), the schedule and path checks, what `run`
# records and prints, and the exit status of `status`. Uses tests/fakes/docker
# and tests/fakes/crontab, so no Docker daemon or cron is needed. Section 9 runs
# the installed line the way cron does (/bin/sh, almost empty environment).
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

TOP="$(mktemp -d)"
trap 'rm -rf "$TOP"' EXIT
BIN="$TOP/bin"
mkdir -p "$BIN"
cp "$HERE/fakes/docker" "$HERE/fakes/crontab" "$BIN/"
chmod +x "$BIN/docker" "$BIN/crontab"
export FAKE_CRONTAB_FILE="$TOP/crontab"
unset DOCKER_HOST DOCKER_CONTEXT   # the runner's own daemon settings must not leak into install

# new_checkout DIR: the repo bits backup-cron.sh and backup.sh need, plus a .env.
new_checkout() {
  local d="$1"
  mkdir -p "$d/scripts" "$d/backups"
  cp "$REPO/backup.sh" "$d/"
  cp "$REPO/scripts/lib.sh" "$REPO/scripts/backup-cron.sh" "$d/scripts/"
  chmod +x "$d/backup.sh" "$d/scripts/backup-cron.sh"
  cat > "$d/.env" <<'EOF'
CALCOM_DB_USER=calcom
CALCOM_DB_NAME=calendso
PLAUSIBLE_DB_USER=plausible
PLAUSIBLE_DB_NAME=plausible_db
PENPOT_DB_USER=penpot
PENPOT_DB_NAME=penpot
N8N_DB_USER=n8n
N8N_DB_NAME=n8n
EOF
}

reset() {
  rm -rf "$TOP/a" "$TOP/b" "$FAKE_CRONTAB_FILE"
  new_checkout "$TOP/a"
  CO="$TOP/a"
  export FAKE_RUNNING="$ALL_PG $ALL_APPS" FAKE_VOLUMES="$ALL_VOLS"
  export FAKE_LOG="$TOP/docker.log" FAKE_CRONTAB_LOG="$TOP/crontab.log"
  unset FAKE_INFO_FAIL FAKE_CRONTAB_LIST_ERR FAKE_CRONTAB_WRITE_FAIL FAKE_PGDUMP_FAIL
  : > "$FAKE_LOG"; : > "$FAKE_CRONTAB_LOG"
}

# bc [ARGS...]: run backup-cron.sh of checkout $CO; sets OUT, ERR, RC.
bc() {
  set +e
  OUT="$(PATH="$BIN:$PATH" "$CO/scripts/backup-cron.sh" "$@" 2>"$TOP/err")"
  RC=$?
  ERR="$(cat "$TOP/err")"
  set -e
}

begin_mark() { printf '# >>> donalabs backup: %s (managed by scripts/backup-cron.sh) >>>' "$1"; }
end_mark() { printf '# <<< donalabs backup: %s <<<' "$1"; }
job_line() { M="$(begin_mark "$1")" awk '$0 == ENVIRON["M"] { getline; print }' "$FAKE_CRONTAB_FILE"; }
count_marks() { grep -cxF -- "$(begin_mark "$1")" "$FAKE_CRONTAB_FILE" || true; }
crontab_writes() { grep -cv '^-l$' "$FAKE_CRONTAB_LOG" || true; }

echo "backup-cron.sh"

# --- 1. install into an empty crontab -----------------------------------------
reset
bc install
L="$(job_line "$CO")"
check "install exits 0" [ "$RC" -eq 0 ]
check "block written once" [ "$(count_marks "$CO")" -eq 1 ]
check "end marker written" grep -qxF -- "$(end_mark "$CO")" "$FAKE_CRONTAB_FILE"
check "default schedule 03:00 daily" [ "${L%% PATH=*}" = "0 3 * * *" ]
check "line calls run of this checkout" grep -qF -- "'$CO/scripts/backup-cron.sh' run" <<< "$L"
check "line puts docker's dir first on PATH" grep -qF -- "PATH='$BIN:/usr/local/sbin:" <<< "$L"
check "no backup.sh flags by default" grep -q " run\$" <<< "$L"

# --- 2. other lines survive install / reinstall / remove byte for byte ---------
reset
cat > "$FAKE_CRONTAB_FILE" <<'EOF'
# my jobs
MAILTO=me@example.com
SHELL=/bin/bash

*/5 * * * * /usr/local/bin/heartbeat --url 'https://x.test/?a=1\%2'
@reboot /home/me/start-thing.sh

EOF
cp "$FAKE_CRONTAB_FILE" "$TOP/orig"
bc install
check "install keeps the existing lines in order (prefix unchanged)" \
  cmp -s "$TOP/orig" <(head -n "$(wc -l < "$TOP/orig")" "$FAKE_CRONTAB_FILE")
bc install --schedule "30 2 * * 1-5" --consistent
check "re-install with new options exits 0" [ "$RC" -eq 0 ]
check "re-install leaves one block" [ "$(count_marks "$CO")" -eq 1 ]
check "re-install replaced the schedule" grep -q '^30 2 \* \* 1-5 PATH=' <<< "$(job_line "$CO")"
check "--consistent passed to backup.sh" grep -q ' run --consistent$' <<< "$(job_line "$CO")"
check "re-install still keeps the other lines" \
  cmp -s "$TOP/orig" <(head -n "$(wc -l < "$TOP/orig")" "$FAKE_CRONTAB_FILE")
bc remove
check "remove exits 0" [ "$RC" -eq 0 ]
check "remove restores the original crontab exactly" cmp -s "$TOP/orig" "$FAKE_CRONTAB_FILE"

# --- 3. idempotent: same install twice does not rewrite -------------------------
reset
bc install --allow-partial
: > "$FAKE_CRONTAB_LOG"
bc install --allow-partial
check "same install again exits 0" [ "$RC" -eq 0 ]
check "same install again says unchanged" grep -q 'unchanged' <<< "$OUT"
check "same install again does not write the crontab" [ "$(crontab_writes)" -eq 0 ]
check "--allow-partial passed to backup.sh" grep -q ' run --allow-partial$' <<< "$(job_line "$CO")"
bc install --schedule $'  0\t4  * *   * '
check "whitespace in the schedule is normalised" grep -q '^0 4 \* \* \* PATH=' <<< "$(job_line "$CO")"

# --- 4. schedules ----------------------------------------------------------------
for good in "@daily" "@weekly" "*/15 * * * *" "0 3 * * sun" "0 3 1,15 * *"; do
  reset
  bc install --schedule "$good"
  check "schedule '$good' accepted" [ "$RC" -eq 0 ]
done
for bad in "" "0 3 * *" "0 3 * * * *" "0 3 * * 1%2" "@reboot" "@sometimes" "0 3 * * ;rm" $'0 3 * * *\n* * * * *'; do
  reset
  printf 'keep me\n' > "$FAKE_CRONTAB_FILE"
  bc install --schedule "$bad"
  check "schedule '${bad//$'\n'/\\n}' rejected with exit 2" [ "$RC" -eq 2 ]
  check "schedule '${bad//$'\n'/\\n}' leaves the crontab alone" [ "$(cat "$FAKE_CRONTAB_FILE")" = "keep me" ]
done
reset
bc install --schedule
check "--schedule without a value exits 2" [ "$RC" -eq 2 ]
bc install --consistant
check "unknown install option exits 2" [ "$RC" -eq 2 ]
check "unknown option writes nothing" [ ! -e "$FAKE_CRONTAB_FILE" ]
bc frobnicate
check "unknown command exits 2" [ "$RC" -eq 2 ]
bc
check "no command exits 2" [ "$RC" -eq 2 ]
bc --help
check "--help exits 0 and shows the commands" bash -c '[ "$1" -eq 0 ] && grep -q "status \[--max-age HOURS\]" <<< "$2"' _ "$RC" "$OUT"

# --- 5. fail closed: never write a crontab we could not read or parse ----------
reset
printf 'precious line\n' > "$FAKE_CRONTAB_FILE"
export FAKE_CRONTAB_LIST_ERR="crontab: cannot open your crontab: Permission denied"
bc install
check "unreadable crontab: install exits 1" [ "$RC" -eq 1 ]
check "unreadable crontab: nothing written" [ "$(crontab_writes)" -eq 0 ]
check "unreadable crontab: the error is shown" grep -q 'Permission denied' <<< "$ERR"
bc remove
check "unreadable crontab: remove exits 1 and writes nothing" bash -c '[ "$1" -eq 1 ] && [ "$2" -eq 0 ]' _ "$RC" "$(crontab_writes)"
unset FAKE_CRONTAB_LIST_ERR

reset
{ printf 'a\n'; begin_mark "$CO"; printf '\n0 3 * * * old\nb\n'; } > "$FAKE_CRONTAB_FILE"
cp "$FAKE_CRONTAB_FILE" "$TOP/orig"
bc install
check "begin marker without end: install exits 1" [ "$RC" -eq 1 ]
check "begin marker without end: crontab untouched" cmp -s "$TOP/orig" "$FAKE_CRONTAB_FILE"
bc remove
check "begin marker without end: remove exits 1, untouched" bash -c '[ "$1" -eq 1 ] && cmp -s "$2" "$3"' _ "$RC" "$TOP/orig" "$FAKE_CRONTAB_FILE"
{ printf 'a\n'; end_mark "$CO"; printf '\n'; } > "$FAKE_CRONTAB_FILE"
bc install
check "stray end marker: install exits 1" [ "$RC" -eq 1 ]

reset
export FAKE_CRONTAB_WRITE_FAIL=1
bc install
check "crontab refuses the table: install exits 1" [ "$RC" -eq 1 ]
check "crontab refuses the table: says nothing changed" grep -q 'nothing was changed' <<< "$ERR"
unset FAKE_CRONTAB_WRITE_FAIL

# --- 6. preconditions for a job that can work ------------------------------------
reset
export FAKE_INFO_FAIL=1
bc install
check "docker unreachable: install exits 1" [ "$RC" -eq 1 ]
check "docker unreachable: nothing written" [ ! -e "$FAKE_CRONTAB_FILE" ]
check "docker unreachable: explains the docker group" grep -q 'docker group' <<< "$ERR"
unset FAKE_INFO_FAIL

reset
rm "$CO/.env"
bc install
check "no .env: install exits 1, nothing written" bash -c '[ "$1" -eq 1 ] && [ ! -e "$2" ]' _ "$RC" "$FAKE_CRONTAB_FILE"

for weird in "with%percent" "it's"; do
  reset
  CO="$TOP/$weird"; rm -rf "$CO"; new_checkout "$CO"
  bc install
  check "checkout path '$weird': install exits 1" [ "$RC" -eq 1 ]
  check "checkout path '$weird': nothing written" [ ! -e "$FAKE_CRONTAB_FILE" ]
  rm -rf "$CO"
done

# Only where /usr/bin:/bin has no real crontab: otherwise this would install
# into the crontab of whoever runs the tests.
if ! PATH=/usr/bin:/bin command -v crontab >/dev/null 2>&1; then
  reset
  set +e
  OUT="$(PATH="/usr/bin:/bin" "$CO/scripts/backup-cron.sh" install 2>&1)"; RC=$?
  set -e
  check "no crontab command: install exits 1 and says to install cron" \
    bash -c '[ "$1" -eq 1 ] && grep -q "install cron" <<< "$2"' _ "$RC" "$OUT"
else
  echo "  skip  no crontab command (a real crontab is in /usr/bin:/bin)"
fi

# --- 7. two checkouts on one host keep their own jobs -----------------------------
reset
new_checkout "$TOP/b"
CO="$TOP/a"; bc install
CO="$TOP/b"; bc install --schedule "0 4 * * *"
check "both checkouts have a block" bash -c '[ "$1" -eq 1 ] && [ "$2" -eq 1 ]' _ "$(count_marks "$TOP/a")" "$(count_marks "$TOP/b")"
CO="$TOP/a"; bc install --schedule "0 1 * * *"
check "re-install of A leaves B's schedule" grep -q '^0 4 ' <<< "$(job_line "$TOP/b")"
check "re-install of A changes A's schedule" grep -q '^0 1 ' <<< "$(job_line "$TOP/a")"
CO="$TOP/a"; bc remove
check "remove of A drops A" [ "$(count_marks "$TOP/a")" -eq 0 ]
check "remove of A keeps B" [ "$(count_marks "$TOP/b")" -eq 1 ]
bc remove
check "remove when not installed exits 0" [ "$RC" -eq 0 ]
check "remove when not installed writes nothing new" [ "$(count_marks "$TOP/b")" -eq 1 ]
bc remove extra
check "remove with an argument exits 2" [ "$RC" -eq 2 ]

# --- 8. run + status --------------------------------------------------------------
reset
bc status
check "status, not installed: exits 1" [ "$RC" -eq 1 ]
bc install
bc status
check "status, installed, never run: exits 0" [ "$RC" -eq 0 ]
check "status, never run: says so" grep -q 'no scheduled run recorded' <<< "$OUT"
bc status --max-age 26
check "status --max-age, never run: exits 1" [ "$RC" -eq 1 ]

umask 022   # even so, backup.sh makes its folder private (0700), scheduled or manual
bc run
check "run, complete backup: exits 0" [ "$RC" -eq 0 ]
check "run: backup folder is private (0700) whatever the caller's umask, like a manual run" \
  [ "$(stat -c %a "$(dirname "$(grep -lx 'STATUS: COMPLETE' "$CO"/backups/*/MANIFEST.txt)")")" = 700 ]
check "run, complete backup: prints nothing (no cron mail)" bash -c '[ -z "$1" ] && [ -z "$2" ]' _ "$OUT" "$ERR"
check "run: backup.sh output appended to backups/backup.log" grep -q 'backup complete' "$CO/backups/backup.log"
check "run: log records the exit code" grep -qx '===== exit 0' "$CO/backups/backup.log"
check "run: log is private (600)" [ "$(stat -c %a "$CO/backups/backup.log")" = 600 ]
check "run: one complete backup folder" [ "$(grep -lx 'STATUS: COMPLETE' "$CO"/backups/*/MANIFEST.txt | wc -l)" -eq 1 ]
read -r E1 R1 OK1 < "$CO/backups/.cron-last-run"
check "run: result file says exit 0 and a complete-run time" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$R1" "$E1" "$OK1"
bc status --max-age 26
check "status after a complete run: exits 0" [ "$RC" -eq 0 ]
check "status after a complete run: says complete" grep -q 'backup complete' <<< "$OUT"

export FAKE_RUNNING=""   # stack stopped: backup.sh exits 1 (INCOMPLETE)
sleep 1
bc run
check "run, incomplete backup: exits 1" [ "$RC" -eq 1 ]
check "run, incomplete backup: one line on stderr (cron mails it)" \
  bash -c '[ "$(wc -l <<< "$1")" -eq 1 ] && grep -q "FAILED (backup.sh exit 1)" <<< "$1" && [ -z "$2" ]' _ "$ERR" "$OUT"
read -r _ R2 OK2 < "$CO/backups/.cron-last-run"
check "run, incomplete: records exit 1, keeps the last complete time" \
  bash -c '[ "$1" = 1 ] && [ "$2" = "$3" ]' _ "$R2" "$OK2" "$OK1"
bc status
check "status after a failed run: exits 1" [ "$RC" -eq 1 ]
check "status after a failed run: points at the log" grep -q 'backup.log' <<< "$ERR"

export FAKE_RUNNING="$ALL_PG $ALL_APPS"
exec 8>>"$CO/backups/.backup.lock"
flock -n 8
bc run
check "run while another backup holds the lock: exits 3" [ "$RC" -eq 3 ]
bc status
check "status after a skipped run: exits 1, says skipped" bash -c '[ "$1" -eq 1 ] && grep -q "another backup was running" <<< "$2"' _ "$RC" "$ERR"
exec 8>&-

# --max-age against an old complete run
printf '%s 0 %s\n' "$(( $(date +%s) - 30 * 3600 ))" "$(( $(date +%s) - 30 * 3600 ))" > "$CO/backups/.cron-last-run"
bc status --max-age 26
check "status --max-age 26, complete run 30 h ago: exits 1" [ "$RC" -eq 1 ]
bc status --max-age 48
check "status --max-age 48, complete run 30 h ago: exits 0" [ "$RC" -eq 0 ]
for bad in 0 -1 abc 1.5; do
  bc status --max-age "$bad"
  check "status --max-age '$bad' exits 2" [ "$RC" -eq 2 ]
done
printf 'garbage\n' > "$CO/backups/.cron-last-run"
bc status
check "status with an unreadable result file: exits 1" [ "$RC" -eq 1 ]
bc run
check "run replaces an unreadable result file" bash -c 'read -r e r o < "$1" && [ "$r" = 0 ] && [ "$o" = "$e" ]' _ "$CO/backups/.cron-last-run"

# --- 9. the installed line works as cron runs it -----------------------------------
# cron: /bin/sh -c "<command>", HOME/LOGNAME/SHELL set, PATH=/usr/bin:/bin, no
# tty, cwd = HOME. A path with spaces checks the quoting.
reset
CO="$TOP/dona labs"; rm -rf "$CO"; new_checkout "$CO"
bc install --schedule "@daily"
L="$(job_line "$CO")"
CMD="${L#@daily }"
set +e
CRON_OUT="$(cd "$TOP" && env -i HOME="$TOP" LOGNAME=test SHELL=/bin/sh PATH=/usr/bin:/bin \
  FAKE_RUNNING="$FAKE_RUNNING" FAKE_VOLUMES="$FAKE_VOLUMES" FAKE_LOG="$FAKE_LOG" \
  /bin/sh -c "$CMD" < /dev/null 2>&1)"
CRON_RC=$?
set -e
check "cron-style run of the installed line exits 0" [ "$CRON_RC" -eq 0 ]
check "cron-style run prints nothing" [ -z "$CRON_OUT" ]
check "cron-style run wrote a complete backup" [ "$(grep -lx 'STATUS: COMPLETE' "$CO"/backups/*/MANIFEST.txt | wc -l)" -eq 1 ]
check "cron-style run recorded exit 0" bash -c 'read -r _ r _ < "$1" && [ "$r" = 0 ]' _ "$CO/backups/.cron-last-run"
rm -rf "$CO"

# --- 10. DOCKER_HOST (rootless Docker) reaches the cron line ----------------------
# install checks `docker info` with the caller's environment; cron has none of
# it, so the daemon address must be in the line or every scheduled run fails.
reset
check "no DOCKER_HOST: none in the line" bash -c '! grep -q "DOCKER_HOST" <<< "$1"' _ "$(bc install; job_line "$CO")"
export FAKE_DOCKER_HOST="unix:///run/user/1000/docker.sock"
DOCKER_HOST="$FAKE_DOCKER_HOST" bc install --schedule "@daily"
check "DOCKER_HOST set: install exits 0" [ "$RC" -eq 0 ]
L="$(job_line "$CO")"
check "DOCKER_HOST set: written to the line" grep -qF -- "DOCKER_HOST='$FAKE_DOCKER_HOST'" <<< "$L"
set +e
CRON_OUT="$(cd "$TOP" && env -i HOME="$TOP" LOGNAME=test SHELL=/bin/sh PATH=/usr/bin:/bin \
  FAKE_DOCKER_HOST="$FAKE_DOCKER_HOST" FAKE_RUNNING="$FAKE_RUNNING" FAKE_VOLUMES="$FAKE_VOLUMES" FAKE_LOG="$FAKE_LOG" \
  /bin/sh -c "${L#@daily }" < /dev/null 2>&1)"
CRON_RC=$?
set -e
check "DOCKER_HOST set: cron-style run reaches the daemon (exit 0)" [ "$CRON_RC" -eq 0 ]
check "DOCKER_HOST set: cron-style run prints nothing" [ -z "$CRON_OUT" ]
unset FAKE_DOCKER_HOST
rm -f "$FAKE_CRONTAB_FILE"
DOCKER_HOST="tcp://h:2375/%x" bc install
check "DOCKER_HOST with %: install exits 1, nothing written" bash -c '[ "$1" -eq 1 ] && [ ! -e "$2" ]' _ "$RC" "$FAKE_CRONTAB_FILE"

echo
echo "backup-cron.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
