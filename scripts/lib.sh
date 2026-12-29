#!/usr/bin/env bash
# =============================================================================
# DonaLabs — shared shell helpers, sourced by the top-level scripts.
# =============================================================================
set -euo pipefail

# Resolve the repo root regardless of where a script is invoked from.
DONALABS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DONALABS_ROOT
ENV_FILE="${DONALABS_ROOT}/.env"

# --- pretty output -----------------------------------------------------------
if [ -t 1 ]; then
  C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'; C_RED='\033[0;31m'; C_BLUE='\033[0;34m'; C_RESET='\033[0m'
else
  C_GREEN=''; C_YELLOW=''; C_RED=''; C_BLUE=''; C_RESET=''
fi
info()  { printf "${C_BLUE}▸ %s${C_RESET}\n" "$*"; }
ok()    { printf "${C_GREEN}✓ %s${C_RESET}\n" "$*"; }
warn()  { printf "${C_YELLOW}! %s${C_RESET}\n" "$*"; }
err()   { printf "${C_RED}✗ %s${C_RESET}\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

# --- preconditions -----------------------------------------------------------
require_docker() {
  command -v docker >/dev/null 2>&1 || { err "docker is not installed"; exit 1; }
  docker compose version >/dev/null 2>&1 || { err "docker compose v2 is required"; exit 1; }
  docker info >/dev/null 2>&1 || { err "cannot reach the Docker daemon (is it running?)"; exit 1; }
}

require_env() {
  if [ ! -f "$ENV_FILE" ]; then
    err "no .env found. Run: ./scripts/generate-secrets.sh"
    exit 1
  fi
}

# One .env line -> ENV_LINE_KEY / ENV_LINE_VAL, the way Docker Compose reads it,
# so the scripts see the same values as the containers (checked against
# `docker compose config` in tests/lib.test.sh). Returns 1 for blank lines,
# comments and anything that is not an assignment. Never shell-evaluates the value.
#   * CRLF line endings, leading indentation, an `export ` prefix and spaces
#     around `=` are accepted; so are `KEY: value` and a leading UTF-8 BOM.
#   * Unquoted value: surrounding whitespace is trimmed and an inline comment
#     (` #` and everything after it) is dropped; `a#b` stays `a#b`.
#   * 'single quotes': literal up to the closing quote.
#   * "double quotes": up to the closing quote, with \\ \" \n \t \r \$ escapes.
#   * Whatever follows the closing quote (e.g. a comment) is ignored.
# Not supported (Compose does them, these scripts do not): ${VAR} interpolation
# inside values and multi-line quoted values. An unterminated quote, which makes
# Compose itself refuse the file, is kept literally.
env_parse_line() {
  local line="${1%$'\r'}" val out="" c i
  line="${line#$'\xef\xbb\xbf'}"
  [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*[=:](.*)$ ]] || return 1
  ENV_LINE_KEY="${BASH_REMATCH[2]}"
  val="${BASH_REMATCH[3]}"
  val="${val#"${val%%[![:space:]]*}"}"
  case "$val" in
    \'*\'*)
      val="${val#\'}"; val="${val%%\'*}" ;;
    \"*)
      for (( i = 1; i < ${#val}; i++ )); do
        c="${val:i:1}"
        if [ "$c" = '"' ]; then ENV_LINE_VAL="$out"; return 0; fi
        if [ "$c" = "\\" ] && [ $(( i + 1 )) -lt ${#val} ]; then
          i=$(( i + 1 ))
          case "${val:i:1}" in
            n) c=$'\n' ;; t) c=$'\t' ;; r) c=$'\r' ;;
            "\\"|'"'|'$') c="${val:i:1}" ;;
            *) c="\\${val:i:1}" ;;
          esac
        fi
        out+="$c"
      done
      val="${val%"${val##*[![:space:]]}"}" ;;   # unterminated: literal
    *)
      val="${val%% #*}"
      val="${val%"${val##*[![:space:]]}"}" ;;
  esac
  ENV_LINE_VAL="$val"
}

# Load .env into the environment WITHOUT shell-evaluating it (values may contain
# spaces, e.g. PENPOT_FLAGS), parsed by env_parse_line. Last assignment wins.
load_env() {
  require_env
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    env_parse_line "$line" || continue
    export "$ENV_LINE_KEY=$ENV_LINE_VAL"
  done < "$ENV_FILE"
}

# Print the value KEY has in env FILE, parsed as load_env does (env_parse_line,
# last assignment wins), so two copies of the same .env that differ only in
# format compare equal. Returns 1 (prints nothing) if KEY is not assigned in FILE.
#   if v="$(env_get "$f" KEY)"; then ...; fi     # never bare under set -e
env_get() {
  local file="$1" want="$2" line found=1 out=""
  while IFS= read -r line || [ -n "$line" ]; do
    env_parse_line "$line" || continue
    [ "$ENV_LINE_KEY" = "$want" ] || continue
    out="$ENV_LINE_VAL" found=0
  done < "$file"
  [ "$found" -eq 0 ] && printf '%s' "$out"
  return "$found"
}

# Keys of env FILE whose value is still the literal GENERATE placeholder of
# .env.example, parsed as load_env does (quotes, CRLF, `export`, inline comment;
# last assignment wins), one per line. Prints only key names, never a value.
env_placeholder_keys() {
  local file="$1" line
  local -A last=()
  local -a order=()
  while IFS= read -r line || [ -n "$line" ]; do
    env_parse_line "$line" || continue
    [ -n "${last[$ENV_LINE_KEY]+x}" ] || order+=("$ENV_LINE_KEY")
    last[$ENV_LINE_KEY]="$ENV_LINE_VAL"
  done < "$file"
  for line in "${order[@]+"${order[@]}"}"; do
    [ "${last[$line]}" != "GENERATE" ] || printf '%s\n' "$line"
  done
}

# Refuse to start anything with placeholder secrets: a .env copied by hand from
# .env.example (instead of generated) would run every database, the Vaultwarden
# admin panel and the encryption keys with the password "GENERATE".
require_generated_secrets() {
  require_env
  local keys
  keys="$(env_placeholder_keys "$ENV_FILE")"
  [ -n "$keys" ] || return 0
  err ".env still holds placeholder secrets (value GENERATE) for:"
  sed 's/^/    /' <<<"$keys" >&2   # key names only, never a value
  err "run ./scripts/generate-secrets.sh: it fills only those and keeps every other value"
  exit 1
}

# --- settings, as Compose resolves them ---------------------------------------
# compose_var VAR DEFAULT: what Compose substitutes for ${VAR:-DEFAULT} in the
# compose files: a variable set in the shell (even empty) wins over .env, and an
# empty result means the default. Use it for anything that must match what the
# containers were started with (where a port is published, a public URL). Not
# after load_env, which overwrites the shell's value with the one in .env.
compose_var() {
  local val=""
  if [ -n "${!1+x}" ]; then
    val="${!1}"
  elif [ -f "$ENV_FILE" ]; then
    val="$(env_get "$ENV_FILE" "$1")" || val=""
  fi
  printf '%s\n' "${val:-$2}"
}

# --- published ports ---------------------------------------------------------
# The host interface the services' ports bind to: ${BIND_ADDR:-127.0.0.1}.
bind_addr() { compose_var BIND_ADDR 127.0.0.1; }

# bind_is_local ADDR: only this host can reach a port bound to ADDR.
bind_is_local() {
  [[ "$1" =~ ^127(\.[0-9]{1,3}){3}$ || "$1" == "::1" || "$1" == "[::1]" ]]
}

# probe_host ADDR: the host to use in a URL that reaches, from this machine, a
# port bound to ADDR. Docker publishes on that address only: with a LAN address
# nothing listens on 127.0.0.1. A wildcard address also covers loopback.
probe_host() {
  case "$1" in
    0.0.0.0)   echo 127.0.0.1 ;;
    ::|"[::]") echo "[::1]" ;;
    "["*)      printf '%s\n' "$1" ;;
    *:*)       printf '[%s]\n' "$1" ;;
    *)         printf '%s\n' "$1" ;;
  esac
}

# Say so before publishing the services outside this host. Only a warning:
# BIND_ADDR is a supported setting (a LAN behind its own firewall).
warn_if_exposed() {
  local bind; bind="$(bind_addr)"
  bind_is_local "$bind" && return 0
  warn "BIND_ADDR=$bind: the services' ports are published beyond this host, over plain HTTP and around Caddy."
  warn "  Docker's published ports usually bypass host firewalls such as ufw, and signups are open until you close them."
  warn "  To keep them on this host set BIND_ADDR=127.0.0.1; for public access use ./scripts/proxy.sh (docs/security.md)."
}

# --- disk space --------------------------------------------------------------
# Below this much free space there is no room for an image update or a backup.
# shellcheck disable=SC2034  # consumed by preflight.sh / health.sh which source this file
DISK_MIN_FREE_GB=10

# `docker info` template with what docker_disks needs. One field per line,
# DockerRootDir last: a path may hold spaces.
# shellcheck disable=SC2034  # consumed by preflight.sh / health.sh which source this file
DOCKER_INFO_FORMAT='{{.MemTotal}}{{"\n"}}{{.Name}}{{"\n"}}{{range .DriverStatus}}{{index . 1}} {{end}}{{"\n"}}{{range .SecurityOptions}}{{.}} {{end}}{{"\n"}}{{.DockerRootDir}}'

# `df -P` of DIR -> DF_DEV DF_SIZE_KB DF_AVAIL_KB; 1 if DIR cannot be measured.
# Columns: filesystem, 1024-blocks, used, available, capacity, mount.
df_of() {
  local line
  line="$(df -Pk -- "$1" 2>/dev/null | tail -n 1)" || return 1
  read -r DF_DEV DF_SIZE_KB _ DF_AVAIL_KB _ <<<"$line" || true
  [[ "${DF_SIZE_KB:-}" =~ ^[0-9]+$ && "${DF_AVAIL_KB:-}" =~ ^[0-9]+$ ]]
}

# docker_disks INFO: the filesystems a local engine writes to, from the output of
# `docker info --format "$DOCKER_INFO_FORMAT"`, one per line as
# "label|size_kb|avail_kb|device|dir" (dir last: it may hold anything). The
# containerd image store keeps the images in containerd's own root, listed only
# when it is another filesystem. When the disk cannot be measured from here it
# prints why and returns 1.
docker_disks() {
  local engine_host="" drivers="" secopts="" root_dir="" this_host ctd_root root_dev
  { IFS= read -r _; IFS= read -r engine_host; IFS= read -r drivers
    IFS= read -r secopts; IFS= read -r root_dir; } <<<"$1" || true
  this_host="$(uname -n 2>/dev/null || true)"
  if [ -n "$engine_host" ] && [ -n "$this_host" ] && [ "$engine_host" != "$this_host" ]; then
    printf '%s\n' "the Docker engine runs on '$engine_host', not on this machine ($this_host)"
    return 1
  fi
  if [ -z "$root_dir" ] || ! df_of "$root_dir"; then
    printf '%s\n' "cannot measure Docker's data directory${root_dir:+ ($root_dir)} from here"
    return 1
  fi
  root_dev="$DF_DEV $DF_SIZE_KB"
  printf '%s|%s|%s|%s|%s\n' "Docker data" "$DF_SIZE_KB" "$DF_AVAIL_KB" "$DF_DEV" "$root_dir"
  ctd_root="${DONALABS_CONTAINERD_ROOT:-/var/lib/containerd}"
  if [[ " $drivers" == *" io.containerd.snapshotter"* && " $secopts" != *" name=rootless"* ]] \
     && df_of "$ctd_root" && [ "$DF_DEV $DF_SIZE_KB" != "$root_dev" ]; then
    printf '%s|%s|%s|%s|%s\n' "images" "$DF_SIZE_KB" "$DF_AVAIL_KB" "$DF_DEV" "$ctd_root"
  fi
}

# --- shared network ----------------------------------------------------------
# EDGE_NETWORK from .env, or the default when it is unset, empty or there is no
# .env yet. Parsed like Compose does: a CRLF .env must not yield "name\r".
edge_network() {
  local net=""
  [ -f "$ENV_FILE" ] && net="$(env_get "$ENV_FILE" EDGE_NETWORK)" || true
  printf '%s\n' "${net:-donalabs_edge}"
}

ensure_network() {
  local net; net="$(edge_network)"
  if ! docker network inspect "$net" >/dev/null 2>&1; then
    docker network create "$net" >/dev/null
    ok "created shared network '$net'"
  fi
}

# --- compose wrapper (always runs from repo root, uses root .env) -------------
dc() { ( cd "$DONALABS_ROOT" && docker compose "$@" ); }

# --- backup completeness -----------------------------------------------------
# The single rule for "is this backup complete?", shared by backup.sh (which
# backups retention counts as good) and scripts/restore.sh (which backups it
# restores without --allow-incomplete), so the two can never disagree.
#
# backup_status DIR: prints the value of the LAST "STATUS: " line of
# DIR/MANIFEST.txt (COMPLETE, INCOMPLETE, ...), or nothing when there is no
# readable MANIFEST.txt or it has no STATUS line. A trailing CR is ignored.
backup_status() {
  local m="$1/MANIFEST.txt" line st=""
  { [ -f "$m" ] && [ -r "$m" ]; } || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in "STATUS: "*) st="${line#STATUS: }" ;; esac
  done < "$m"
  printf '%s' "$st"
}

# backup_is_complete DIR: true only if DIR's last STATUS line is exactly
# "STATUS: COMPLETE". No MANIFEST.txt, no STATUS line (a backup killed mid-run,
# or one from before the marker existed) or any other value is INCOMPLETE.
# It does not check the files the manifest lists; restore.sh does that too.
backup_is_complete() { [ "$(backup_status "$1")" = "COMPLETE" ]; }

# backup_scope DIR: prints what a partial-by-design backup covers ("open-webui",
# from `backup.sh --only open-webui`), or nothing for a full one. Backups without
# a "scope" line (every one from before --only existed) are full.
backup_scope() {
  local m="$1/MANIFEST.txt" line
  { [ -f "$m" ] && [ -r "$m" ]; } || return 0
  line="$(grep -m1 '^scope ' "$m" || true)"
  line="${line%$'\r'}"
  printf '%s' "${line#scope }"
}

# --- service metadata --------------------------------------------------------
# Postgres databases as "container:user_var:db_var".
# shellcheck disable=SC2034  # consumed by backup.sh / restore.sh which source this file
PG_DATABASES=(
  "donalabs-calcom-db:CALCOM_DB_USER:CALCOM_DB_NAME"
  "donalabs-plausible-db:PLAUSIBLE_DB_USER:PLAUSIBLE_DB_NAME"
  "donalabs-penpot-db:PENPOT_DB_USER:PENPOT_DB_NAME"
  "donalabs-n8n-db:N8N_DB_USER:N8N_DB_NAME"
)

# Named data volumes to snapshot (Postgres data is captured via pg_dump instead).
# shellcheck disable=SC2034  # consumed by backup.sh / restore.sh which source this file
DATA_VOLUMES=(
  "donalabs_vaultwarden_data"
  "donalabs_open_webui_data"
  "donalabs_n8n_data"
  "donalabs_penpot_assets"
  "donalabs_plausible_data"
  "donalabs_plausible_event_data"
)

# Container names that are meant to be up all the time, one per line: every
# service of the root compose file, with the profiles active in .env, whose
# restart policy is `always` or `unless-stopped`. One-shot jobs (no policy) and
# profile-gated tools such as yt-dlp are left out. Fails if Compose cannot
# resolve the file. The resolved config holds every secret: awk prints names only.
always_on_containers() {
  dc config 2>/dev/null | awk '
    function flush() {
      if (svc != "" && keep) print (name != "" ? name : project "-" svc "-1")
      svc = name = ""; keep = 0
    }
    { v = $2; gsub(/["\047]/, "", v) }
    /^name:/ { project = v }
    /^[^ ]/  { flush(); in_services = ($1 == "services:"); next }
    !in_services { next }
    /^  [^ ]/ { flush(); svc = $1; sub(/:$/, "", svc); gsub(/["\047]/, "", svc); next }
    /^    container_name:/ { name = v }
    /^    restart:/ { keep = (v == "always" || v == "unless-stopped") }
    END { flush() }'
}

# Health probes as "label|url" (checked from the host against published ports).
# Address and ports are the ones Compose publishes on (compose_var): a BIND_ADDR
# or *_HOST_PORT set in the shell wins over .env there, so it must here too, or
# a healthy stack started that way is probed where nothing listens.
health_targets() {
  require_env
  local host; host="$(probe_host "$(bind_addr)")"
  cat <<EOF
vaultwarden|http://${host}:$(compose_var VW_HOST_PORT 8200)/alive
calcom|http://${host}:$(compose_var CALCOM_HOST_PORT 3000)/auth/login
plausible|http://${host}:$(compose_var PLAUSIBLE_HOST_PORT 8210)/api/health
penpot|http://${host}:$(compose_var PENPOT_HOST_PORT 9001)/readyz
n8n|http://${host}:$(compose_var N8N_HOST_PORT 5678)/healthz
open-webui|http://${host}:$(compose_var OPENWEBUI_HOST_PORT 3001)/health
EOF
}
