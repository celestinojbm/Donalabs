#!/usr/bin/env bash
# =============================================================================
# DonaLabs — health check
# Probes each service's health endpoint on its published port (at BIND_ADDR, or
# loopback when that is a wildcard such as 0.0.0.0) and prints a table
# plus the Docker container health status. Address and ports are resolved as
# Compose does: a BIND_ADDR or *_HOST_PORT set in the shell wins over .env.
#
# Exit status (safe to use from cron or a deploy script):
#   0  every endpoint answered 2xx/3xx, every always-on container is running and
#      none is unhealthy/restarting
#   1  anything else: an endpoint down or erroring, a container stopped, missing,
#      `unhealthy` or stuck `restarting`, no .env, or nothing was probed at all
#      (a check that checked nothing never reports success), or a disk Docker
#      writes to with under 2 GB free
#
# Disk space: it measures the filesystems Docker writes to and the one holding
# backups/. Under 10 GB free only warns (no room for an update or a backup).
# Under 2 GB on a Docker disk fails: once it is full the databases stop taking
# writes, while every endpoint may still answer. backups/ on a disk of its own
# never fails, and neither does a disk that cannot be measured from here.
#
# It also checks, from inside the Open WebUI container, that the model provider
# it was configured with answers. That check only warns: it never changes the
# exit status (a stack whose model backend is down or unset is still up).
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

require_docker
require_env

# Read the targets BEFORE the loop: inside `< <(...)` a failure is invisible and
# the loop would just run zero times, then report success.
targets="$(health_targets)" || { err "could not read the health targets"; exit 1; }

rc=0

echo "== Container status =="
dc ps --format 'table {{.Name}}\t{{.Status}}' 2>/dev/null || dc ps
# A container can still answer HTTP while Docker marks it unhealthy, or answer
# between crashes while it is restart-looping: both make the stack not healthy.
# If Compose cannot list them (e.g. a version without .Health in --format), say
# so: the endpoint probes still decide the exit status, but the skip is visible.
if ps_out="$(dc ps --format '{{.Name}} {{.State}} {{.Health}}' 2>/dev/null)"; then
  bad="$(awk '$2 == "restarting" || $3 == "unhealthy" { print $1 " (" ($3 == "unhealthy" ? "unhealthy" : $2) ")" }' <<< "$ps_out")"
else
  bad=""
  warn "could not read container state/health from docker compose: container health NOT checked"
fi
if [ -n "$bad" ]; then
  rc=1
  while IFS= read -r line; do err "container not healthy: $line"; done <<< "$bad"
fi
# `compose ps` leaves out containers that are not running, and most have no
# endpoint below: with Penpot's exporter, MCP server or Valkey down, every probe
# still answers. So compare what should be up with what is. By container name in
# `docker ps`, not by Compose project: a service started on its own with
# `docker compose -f services/<name>/docker-compose.yml` is in another project.
if expected="$(always_on_containers)" && [ -n "$expected" ] \
   && all_out="$(docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}' 2>/dev/null)"; then
  while IFS= read -r name; do
    IFS='|' read -r state status <<< "$(awk -F'|' -v n="$name" '$1 == n { print $2 "|" $3; exit }' <<< "$all_out")"
    [ "${state:-}" != running ] || [[ "$status" == *"(unhealthy)"* ]] || continue
    ! grep -q "^${name} (" <<< "$bad" || continue   # already reported above
    rc=1
    if [ "${state:-}" = running ]; then
      err "container not healthy: ${name} (unhealthy)"
    else
      err "container not running: ${name} (${status:-no such container})"
    fi
  done <<< "$expected"
else
  warn "could not list the expected containers: stopped or missing ones NOT checked"
fi
echo
echo "== Endpoint probes =="
printf "%-14s %-8s %s\n" "SERVICE" "HTTP" "URL"
printf "%-14s %-8s %s\n" "-------" "----" "---"

probed=0
while IFS='|' read -r label url; do
  [ -z "$label" ] && continue
  probed=$((probed+1))
  # No -f: with it curl exits 22 on 4xx/5xx AFTER printing the code, and a
  # `|| echo 000` fallback then glued "000" onto it ("503000"). Without -f the
  # exit status only means "no HTTP answer", and -w then prints 000 by itself.
  # --noproxy: these are this host's own ports, and an http_proxy whose no_proxy
  # lists only localhost would otherwise be asked for a LAN BIND_ADDR.
  code="$(curl -sS --noproxy '*' -o /dev/null -m 5 -w '%{http_code}' "$url" 2>/dev/null)" || true
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
  # any 2xx/3xx counts as reachable (some apps redirect the health path)
  case "$code" in
    2*|3*) printf "${C_GREEN}%-14s %-8s %s${C_RESET}\n" "$label" "$code" "$url" ;;
    *)     printf "${C_RED}%-14s %-8s %s${C_RESET}\n" "$label" "$code" "$url"; rc=1 ;;
  esac
done <<< "$targets"

# --- disk space ---------------------------------------------------------------
# preflight.sh checks the disk before the first start; images left behind by
# updates, backups and the databases fill it afterwards.
DISK_CRITICAL_GB=2
disk_rc=0 disk_low=0 seen_disks=""

# judge_free LABEL SIZE_KB AVAIL_KB DEVICE DIR
judge_free() {
  local tenths=$(( $3 * 1024 / 100000000 )) size=$(( $2 * 1024 / 1000000000 )) where
  where="disk for $1 ($5): $(( tenths / 10 )).$(( tenths % 10 )) GB free of ${size} GB"
  seen_disks+="|$4 $2|"
  if [ "$tenths" -ge $(( DISK_MIN_FREE_GB * 10 )) ]; then
    ok "$where"; return 0
  fi
  disk_low=1
  if [ "$tenths" -lt $(( DISK_CRITICAL_GB * 10 )) ] && [ "$1" != backups ]; then
    err "$where: almost full, the databases stop taking writes when it runs out"
    disk_rc=1
  else
    warn "$where: under ${DISK_MIN_FREE_GB} GB leaves no room for an image update or a backup"
  fi
}

echo
echo "== Disk space =="
info_out="$(docker info --format "$DOCKER_INFO_FORMAT" 2>/dev/null)" || info_out=""
if disks="$(docker_disks "$info_out")"; then
  while IFS='|' read -r label size_kb avail_kb dev dir; do
    judge_free "$label" "$size_kb" "$avail_kb" "$dev" "$dir"
  done <<< "$disks"
else
  warn "Docker's disk not checked: $disks"
fi
# Only when it is another filesystem (a USB disk, a NAS): otherwise already said.
backups_dir="${DONALABS_ROOT}/backups"
[ -d "$backups_dir" ] || backups_dir="$DONALABS_ROOT"
if ! df_of "$backups_dir"; then
  warn "disk for backups not checked: cannot measure $backups_dir"
elif [[ "$seen_disks" != *"|$DF_DEV $DF_SIZE_KB|"* ]]; then
  judge_free backups "$DF_SIZE_KB" "$DF_AVAIL_KB" "$DF_DEV" "$backups_dir"
fi
if [ "$disk_low" -eq 1 ]; then
  warn "  See what uses it: docker system df, and du -sh backups/*"
  warn "  Old image versions stay after an update; docker image prune -a deletes every image no container uses."
fi

# --- Open WebUI model provider (advisory) -------------------------------------
# Open WebUI can be healthy and still useless: with no model provider, or one it
# cannot reach (typically an Ollama on the host listening only on 127.0.0.1),
# every chat fails. Probe the providers the container was started with, FROM
# INSIDE the container (that is the network Open WebUI uses), with the
# container's own env: the API key never leaves it. Nor is it in any argv (the
# container's processes show in the host's `ps`): the builtin printf pipes the
# header to `curl -H @-`, which reads it from stdin.
# Advisory only: the exit status above still means "services up", so cron does
# not flag a stack that is up because a model backend is down or unset. A
# provider added in Admin Panel → Settings → Connections is not checked.
# probe always prints a code: an empty one would shift the fields that follow.
# shellcheck disable=SC2016  # $VARS expand inside the container, not here
OWUI_PROBE='
probe() { c="$(curl -s -o /dev/null -m 5 -w "%{http_code}" "$@" 2>/dev/null)" || true; printf "%s" "${c:-000}"; }
o="${OLLAMA_BASE_URL%/}"; a="${OPENAI_API_BASE_URL%/}"
[ -z "$o$a" ] || command -v curl >/dev/null 2>&1 || { echo nocurl; exit 0; }
[ -z "$o" ] || printf "ollama %s %s\n" "$(probe "$o/api/tags")" "$o"
[ -z "$a" ] || printf "openai %s %s\n" "$(printf "Authorization: Bearer %s\n" "${OPENAI_API_KEY:-}" | probe -H @- "$a/models")" "$a"
:'
OWUI_CONTAINER="donalabs-open-webui"

echo
echo "== Open WebUI model provider =="
if ! prov="$(docker exec "$OWUI_CONTAINER" sh -c "$OWUI_PROBE" 2>/dev/null)"; then
  warn "not checked: cannot run a command in ${OWUI_CONTAINER} (not running?)"
elif [ "$prov" = nocurl ]; then
  warn "not checked: curl is not available in ${OWUI_CONTAINER}"
elif [ -z "$prov" ]; then
  warn "none set: OPENWEBUI_OLLAMA_BASE_URL and OPENWEBUI_OPENAI_API_BASE_URL are empty in the container."
  warn "  Chats have no model unless one was added in Admin Panel → Settings → Connections."
  warn "  Set one in .env, then: docker compose -f services/open-webui/docker-compose.yml up -d"
else
  while read -r kind code url; do
    [ -n "$kind" ] || continue
    url="$(sed -E 's#://[^/@]*@#://#' <<< "$url")"   # never print user:pass@
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
    case "$kind:$code" in
      *:2??) ok "${kind}: ${url} answered ${code}" ;;
      openai:401|openai:403)
        warn "${kind}: ${url} answered ${code}: the key was refused (check OPENWEBUI_OPENAI_API_KEY)" ;;
      *:000)
        warn "${kind}: ${url} unreachable from the container"
        if [ "$kind" = ollama ] && [[ "$url" == *host.docker.internal* ]]; then
          warn "  Ollama on the host listens only on 127.0.0.1 by default, which containers cannot reach."
          warn "  Make it listen on the Docker bridge instead (docker0, by default 172.17.0.1):"
          warn "  OLLAMA_HOST=172.17.0.1:11434. Local tools then use that address too."
          warn "  (0.0.0.0 also works but exposes Ollama, which has no auth, to your network)."
        fi ;;
      *)     warn "${kind}: ${url} answered ${code}" ;;
    esac
  done <<< "$prov"
fi

echo
if [ "$probed" -eq 0 ]; then
  err "no endpoint was probed: nothing was checked"
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  warn "one or more services not healthy"
elif [ "$disk_rc" -ne 0 ]; then
  warn "services up, but the disk is almost full: free space now"
else
  ok "all ${probed} probed services reachable"
fi
[ "$rc" -eq 0 ] && [ "$disk_rc" -eq 0 ] || exit 1
