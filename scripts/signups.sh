#!/usr/bin/env bash
# =============================================================================
# DonaLabs — open / close self-registration ("signups") in one step
#
#   ./scripts/signups.sh [status]           show each service's signup setting
#   ./scripts/signups.sh lock [svc...]      close signups (default: every service)
#   ./scripts/signups.sh unlock svc...      reopen signups for the named services
#
#   Services: vaultwarden plausible penpot open-webui
#   --no-apply   only edit .env; do not recreate running containers
#
# After first run every service must have its signups closed (README "Next
# steps", docs/security.md). By hand that is four different variables with four
# different spellings, and one of them (Penpot) is easy to get wrong: Penpot
# enables registration BY DEFAULT, so removing `enable-registration` from
# PENPOT_FLAGS is not enough; it needs `disable-registration`.
#
# What it does:
#   * Edits .env atomically (0600 temp file + rename, like generate-secrets.sh):
#     a crash or full disk leaves the previous .env intact. A symlinked .env is
#     updated at its target; CRLF endings and every other line are kept as is.
#   * Rewrites every assignment of the key it changes (the last one is the one
#     Compose uses) or appends one when the key is missing.
#   * Recreates only the affected containers that are RUNNING (`docker compose
#     up -d --no-deps`), so the new value takes effect; stopped services are not
#     started, they pick it up on their next start.
#   * Never prints .env values other than these four non-secret settings.
#
# Exit codes: 0 ok (status: every service closed) · 1 error · 2 status: at least
# one service open, in .env or in a running container (usable from cron or a
# monitor).
#
# Status shows two things per service: the value in .env and, for each running
# container, the value it was started with (`docker inspect`). They differ when
# .env was edited without recreating the container: the old value is still the
# one in force. `lock` also recreates such stale containers.
#
# Limits, stated rather than hidden:
#   * Open WebUI keeps ENABLE_SIGNUP in its database once an admin saves its
#     Admin Panel -> Settings page (saving any field there stores it too); from
#     then on that value wins over .env. Check it there too.
#   * Vaultwarden: saving anything in /admin writes /data/config.json, whose
#     values (SIGNUPS_ALLOWED included) win over .env. Check "Allow new
#     signups" in /admin too.
#   * Cal.com has no signup switch in this stack (keep it on 127.0.0.1 / behind
#     Caddy) and n8n has no open signup; neither is handled here.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

SERVICES=(vaultwarden plausible penpot open-webui)

usage() { sed -n '5,10p' "$0" | sed 's/^# \{0,1\}//'; }

# --- per-service rules -------------------------------------------------------
svc_key() {
  case "$1" in
    vaultwarden) echo VW_SIGNUPS_ALLOWED ;;
    plausible)   echo PLAUSIBLE_DISABLE_REGISTRATION ;;
    penpot)      echo PENPOT_FLAGS ;;
    open-webui)  echo OPENWEBUI_ENABLE_SIGNUP ;;
    *) return 1 ;;
  esac
}
# Compose services whose environment carries the key, and their containers.
svc_compose() {
  case "$1" in
    vaultwarden) echo vaultwarden ;;
    plausible)   echo plausible ;;
    penpot)      echo penpot-frontend penpot-backend ;;
    open-webui)  echo open-webui ;;
  esac
}
# Name of the variable inside the container (what the compose file maps to).
svc_cvar() {
  case "$1" in
    vaultwarden) echo SIGNUPS_ALLOWED ;;
    plausible)   echo DISABLE_REGISTRATION ;;
    penpot)      echo PENPOT_FLAGS ;;
    open-webui)  echo ENABLE_SIGNUP ;;
  esac
}
# Default each compose file uses when the key is unset or empty (${VAR:-...}).
PENPOT_DEFAULT_FLAGS="enable-registration enable-login-with-password disable-email-verification disable-secure-session-cookies enable-prepl-server enable-mcp"
svc_default() {
  case "$1" in
    vaultwarden) echo true ;;
    plausible)   echo false ;;
    penpot)      echo "$PENPOT_DEFAULT_FLAGS" ;;
    open-webui)  echo true ;;
  esac
}

has_word() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Is signup CLOSED for service $1 with effective value $2? Only values whose
# meaning is certain count as closed; anything else is reported as open, the
# safe side for a security check.
#   Vaultwarden: "false" (any case).
#   Plausible:   "true" or "invite_only" (case-sensitive: it converts the value
#                to an Elixir atom).
#   Penpot:      `disable-registration` and no `enable-registration`.
#   Open WebUI:  anything but "true" (it compares .lower() == "true").
is_closed() {
  local v="$2"
  case "$1" in
    vaultwarden) [ "$(lower "$v")" = false ] ;;
    plausible)   [ "$v" = true ] || [ "$v" = invite_only ] ;;
    penpot)      has_word disable-registration "$v" && ! has_word enable-registration "$v" ;;
    open-webui)  [ "$(lower "$v")" != true ] ;;
  esac
}

# Value .env must hold for service $1 to be closed/open, given current value $3.
# Penpot keeps its other flags and only swaps the registration one.
target_value() {
  local svc="$1" want="$2" cur="$3" w out=""
  local -a words=()
  case "$svc:$want" in
    vaultwarden:closed) echo false ;;
    vaultwarden:open)   echo true ;;
    plausible:closed)   echo true ;;
    plausible:open)     echo false ;;
    open-webui:closed)  echo false ;;
    open-webui:open)    echo true ;;
    penpot:*)
      # read -a splits on whitespace WITHOUT globbing: an unquoted `for w in
      # $cur` would turn a `*` in PENPOT_FLAGS into file names in .env.
      read -ra words <<< "$cur" || true
      for w in "${words[@]}"; do
        case "$w" in enable-registration|disable-registration) ;; *) out+="$w " ;; esac
      done
      if [ "$want" = closed ]; then out+="disable-registration"; else out="enable-registration $out"; fi
      echo "${out% }" ;;
  esac
}

# Effective value of $1's key: .env if set and non-empty, else the compose default.
effective_value() {
  local v=""
  v="$(env_get "$ENV_FILE" "$(svc_key "$1")")" || true
  [ -n "$v" ] || v="$(svc_default "$1")"
  printf '%s' "$v"
}

# Value container $2 (of service $1) was started with; fails if it cannot be
# inspected. Only that one variable is extracted: nothing else is printed.
live_value() {
  local envs line var; var="$(svc_cvar "$1")"
  envs="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$2" 2>/dev/null)" || return 1
  while IFS= read -r line; do
    case "$line" in "$var="*) printf '%s' "${line#*=}"; return 0 ;; esac
  done <<< "$envs"
  svc_default "$1"        # not set in the container: the image default
}

state_of() { if is_closed "$1" "$2"; then echo closed; else echo open; fi; }

# RUNNING = names of running containers, or empty when Docker is unreachable.
read_running() {
  RUNNING=""
  command -v docker >/dev/null 2>&1 || return 1
  RUNNING="$(docker ps --format '{{.Names}}' 2>/dev/null)" || { RUNNING=""; return 1; }
}
is_running() { grep -qx -- "$1" <<< "$RUNNING"; }

# --- .env rewrite (atomic) ---------------------------------------------------
# Resolve a symlinked .env to its target, like generate-secrets.sh does.
resolve_env_file() {
  require_env
  if [ -L "$ENV_FILE" ]; then
    ENV_FILE="$(readlink -f "$ENV_FILE")" || { err ".env is a symlink that cannot be resolved"; exit 1; }
  fi
  [ -f "$ENV_FILE" ] || { err "$ENV_FILE is not a regular file"; exit 1; }
}

# Quote for .env so that Compose and env_parse_line read back exactly $1.
env_quote() {
  if [[ "$1" =~ ^[A-Za-z0-9_.:/@,+-]+([[:space:]][A-Za-z0-9_.:/@,+-]+)*$ ]]; then
    printf '%s' "$1"
  else
    printf "'%s'" "$1"     # values here never contain a single quote
  fi
}

# write_env KEY=VALUE...  (one rewrite for all keys)
write_env() {
  local -A want=() seen=()
  local kv line raw cr crlf=0 tmp owner
  for kv in "$@"; do want["${kv%%=*}"]="${kv#*=}"; done
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")"
  # shellcheck disable=SC2064  # expand now: $tmp is local
  trap "rm -f '$tmp'" EXIT
  while IFS= read -r raw || [ -n "$raw" ]; do
    cr=""; if [[ "$raw" == *$'\r' ]]; then cr=$'\r'; crlf=1; fi
    line="${raw%$'\r'}"
    if env_parse_line "$line" && [ -n "${want[$ENV_LINE_KEY]+x}" ]; then
      [[ "$line" =~ ^([[:space:]]*(export[[:space:]]+)?) ]]
      printf '%s%s=%s%s\n' "${BASH_REMATCH[1]}" "$ENV_LINE_KEY" \
        "$(env_quote "${want[$ENV_LINE_KEY]}")" "$cr" >> "$tmp"
      seen["$ENV_LINE_KEY"]=1
      continue
    fi
    printf '%s\n' "$raw" >> "$tmp"
  done < "$ENV_FILE"
  # A last line without newline was rewritten with one above; keys never seen
  # are appended (with the file's own line ending).
  cr=""; [ "$crlf" -eq 0 ] || cr=$'\r'
  for kv in "${!want[@]}"; do
    [ -n "${seen[$kv]+x}" ] || printf '%s=%s%s\n' "$kv" "$(env_quote "${want[$kv]}")" "$cr" >> "$tmp"
  done
  if [ "$(id -u)" -eq 0 ]; then
    owner="$(stat -c %u:%g "$ENV_FILE" 2>/dev/null || stat -f %u:%g "$ENV_FILE")"
    chown "$owner" "$tmp"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
  trap - EXIT
}

# --- commands ------------------------------------------------------------------
cmd_status() {
  require_env
  local s v any_open=0 note c cs live docker_ok=1
  read_running || docker_ok=0
  for s in "${SERVICES[@]}"; do
    v="$(effective_value "$s")"
    note=""
    env_get "$ENV_FILE" "$(svc_key "$s")" >/dev/null 2>&1 || note=" (not in .env: compose default)"
    if is_closed "$s" "$v"; then
      ok "$(printf '%-12s closed  .env %s%s' "$s" "$(svc_key "$s")" "$note")"
    else
      warn "$(printf '%-12s OPEN    .env %s%s' "$s" "$(svc_key "$s")" "$note")"
      any_open=1
    fi
    [ "$docker_ok" -eq 1 ] || continue
    for cs in $(svc_compose "$s"); do
      c="donalabs-$cs"
      is_running "$c" || continue
      if ! live="$(live_value "$s" "$c")"; then
        warn "$(printf '%-12s ?       %s: cannot inspect it' '' "$c")"
        continue
      fi
      if is_closed "$s" "$live"; then
        ok "$(printf '%-12s closed  running %s' '' "$c")"
      else
        warn "$(printf '%-12s OPEN    running %s' '' "$c")"
        any_open=1
      fi
      [ "$(state_of "$s" "$live")" = "$(state_of "$s" "$v")" ] \
        || warn "$(printf '%-12s         %s runs a value older than .env: recreate it' '' "$c")"
    done
  done
  [ "$docker_ok" -eq 1 ] || echo "  (Docker unreachable: running containers not checked)"
  echo "  (Open WebUI Admin Panel and Vaultwarden /admin: a setting saved there overrides both)"
  if [ "$any_open" -eq 1 ]; then
    echo "  close them with: ./scripts/signups.sh lock"
    return 2
  fi
}

# cmd_set closed|open APPLY svc...
cmd_set() {
  local want="$1" apply="$2"; shift 2
  local s cur tgt
  local -a edits=() changed=()
  resolve_env_file
  for s in "$@"; do
    cur="$(effective_value "$s")"
    if { [ "$want" = closed ] && is_closed "$s" "$cur"; } || { [ "$want" = open ] && ! is_closed "$s" "$cur"; }; then
      info "$s: already $want"
      continue
    fi
    tgt="$(target_value "$s" "$want" "$cur")"
    edits+=("$(svc_key "$s")=$tgt")
    changed+=("$s")
  done
  if [ "${#edits[@]}" -gt 0 ]; then
    write_env "${edits[@]}"
    for s in "${changed[@]}"; do ok "$s: signups $want in .env ($(svc_key "$s"))"; done
  fi
  if [ "$apply" -eq 0 ]; then
    [ "${#changed[@]}" -eq 0 ] || info "--no-apply: running containers keep the old value until recreated"
    return 0
  fi
  apply_services "$want" "$@"
}

# Recreate every running container of the given services whose value is not
# the wanted one (just changed in .env, or stale from an earlier hand edit), so
# it reads .env again. Stopped services are left stopped.
#   apply_services closed|open svc...
apply_services() {
  local want="$1"; shift
  local s cs c live
  local -a up=()
  if ! read_running; then
    err ".env is updated, but Docker is unreachable: running containers were not checked."
    err "Once it is up: ./scripts/signups.sh status"
    return 1
  fi
  for s in "$@"; do
    local any=0
    for cs in $(svc_compose "$s"); do
      c="donalabs-$cs"
      is_running "$c" || continue
      any=1
      # Cannot inspect it: recreate, the safe choice.
      if live="$(live_value "$s" "$c")" && [ "$(state_of "$s" "$live")" = "$want" ]; then continue; fi
      up+=("$cs")
    done
    [ "$any" -eq 1 ] || info "$s: not running; takes effect when started"
  done
  [ "${#up[@]}" -gt 0 ] || return 0
  info "recreating: ${up[*]}"
  if ! dc up -d --no-deps "${up[@]}"; then
    err "docker compose up failed; .env is already updated. Retry: docker compose up -d --no-deps ${up[*]}"
    return 1
  fi
  ok "recreated: ${up[*]}"
}

# --- argument parsing --------------------------------------------------------
CMD="${1:-status}"
[ "$#" -eq 0 ] || shift
APPLY=1
declare -a TARGETS=()
for a in "$@"; do
  case "$a" in
    --no-apply) APPLY=0 ;;
    -h|--help) usage; exit 0 ;;
    -*) err "unknown option: $a"; usage >&2; exit 1 ;;
    *)
      svc_key "$a" >/dev/null || { err "unknown service: $a (one of: ${SERVICES[*]})"; exit 1; }
      has_word "$a" "${TARGETS[*]:-}" || TARGETS+=("$a") ;;
  esac
done

case "$CMD" in
  status)
    if [ "${#TARGETS[@]}" -gt 0 ] || [ "$APPLY" -eq 0 ]; then err "status takes no arguments"; exit 1; fi
    rc=0; cmd_status || rc=$?
    exit "$rc" ;;
  lock)
    [ "${#TARGETS[@]}" -gt 0 ] || TARGETS=("${SERVICES[@]}")
    cmd_set closed "$APPLY" "${TARGETS[@]}" ;;
  unlock)
    # Reopening is the risky direction: never "all" by default.
    [ "${#TARGETS[@]}" -gt 0 ] || { err "unlock needs the service(s) to reopen: ${SERVICES[*]}"; exit 1; }
    cmd_set open "$APPLY" "${TARGETS[@]}"
    warn "signups are OPEN for: ${TARGETS[*]}. Close them again with: ./scripts/signups.sh lock" ;;
  -h|--help|help) usage ;;
  *) err "unknown command: $CMD"; usage >&2; exit 1 ;;
esac
