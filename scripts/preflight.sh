#!/usr/bin/env bash
# =============================================================================
# DonaLabs — preflight: can THIS host run the full stack?
#
#   ./scripts/preflight.sh
#
# Read-only: it starts, pulls and writes nothing, and needs no .env, so it can
# run on a fresh host before generate-secrets.sh / start.sh. It checks what the
# stack and its scripts need and prints one line per check:
#
#   bash        4+       the scripts use associative arrays, ${x,,} and mapfile
#                        (macOS ships 3.2). This is the `bash` the scripts'
#                        `#!/usr/bin/env bash` finds in PATH.
#   openssl, curl        generate-secrets.sh and health.sh
#   Docker Engine 24+    reachable by this user
#   Docker Compose 2.20+ the `docker compose` plugin; the root docker-compose.yml
#                        uses `include:`, which older Compose rejects
#   RAM                  as seen by the Docker engine: < 7 GiB fails (8 GB is the
#                        minimum; an 8 GB machine reports ~7.6 GiB), < 15 GiB
#                        warns (16 GB is the comfortable size)
#   disk                 each filesystem Docker writes to: < 60 GB fails
#                        (~27 GB of images + databases + backups), < 10 GB free
#                        fails (no room for an update or a backup), < 30 GB free
#                        warns (a first pull of every image needs ~27 GB)
#   host ports           the six *_HOST_PORT on BIND_ADDR (shell, then .env if
#                        there is one, then the defaults): each a valid number,
#                        no two alike, and none taken by another container or
#                        process. Published by this stack's own container is
#                        fine, so it can be re-run while the stack is up.
#
# Where Docker writes: DockerRootDir (volumes, containers) and, with the
# containerd image store (the default on a fresh Engine 29+ install),
# containerd's root, where the stock docker.service puts the images:
# /var/lib/containerd, or $DONALABS_CONTAINERD_ROOT if containerd's config.toml
# moved it. A rootless engine keeps its own containerd under DockerRootDir. When
# the engine runs on another machine (Docker Desktop's VM, a remote context or
# DOCKER_HOST), its disk cannot be measured from here and only a warning says so.
#
# The thresholds come from docs/operational-readiness.md §6–§9 (sizes in GB are
# 10^9 bytes, as disks are sold). Not checked: DNS, Caddy's 80/443 (free or
# reachable), CPU count.
#
# Taken ports come from `docker ps` and from the kernel's list of listening
# sockets (/proc/net/tcp*, Linux only, no root needed). That list does not say
# whether a [::] listener is IPv6-only; it counts as taking the IPv4 port too,
# which is what it does by default.
#
# Exit status: 0 when nothing failed (warnings allowed), 1 otherwise.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

MIN_DOCKER_MAJOR=24
MIN_COMPOSE_MAJOR=2 MIN_COMPOSE_MINOR=20
MIN_RAM_MIB=7168        # 7 GiB: below this, the documented 8 GB minimum is not met
OK_RAM_MIB=15360        # 15 GiB: a 16 GB machine reports a bit under 16 GiB
MIN_DISK_GB=60
MIN_FREE_GB=10
OK_FREE_GB=30

FAILS=0 WARNS=0
pass()    { ok "$*"; }
problem() { err "$*"; FAILS=$((FAILS + 1)); }
caution() { warn "$*"; WARNS=$((WARNS + 1)); }

# MiB -> "N.N GiB", rounded to the nearest tenth, without floating point.
gib() { local t=$(( ($1 * 10 + 512) / 1024 )); printf '%d.%d GiB' "$(( t / 10 ))" "$(( t % 10 ))"; }

# "MAJOR.MINOR..." (optionally with a leading v) -> "MAJOR MINOR"; 1 if unparsable.
major_minor() {
  [[ "${1#v}" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
  printf '%d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
}

echo "DonaLabs preflight: can this host run the full stack?"

# --- tools the scripts need --------------------------------------------------
if ! command -v bash >/dev/null 2>&1; then
  problem "bash is not in PATH (the scripts run with #!/usr/bin/env bash)"
else
  bash_v="$(bash -c 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"' 2>/dev/null || true)"
  if ! read -r bmaj _ < <(major_minor "$bash_v"); then
    problem "cannot tell the version of the bash in PATH ($(command -v bash))"
  elif [ "$bmaj" -ge 4 ]; then
    pass "bash $bash_v (4+ needed)"
  else
    problem "bash $bash_v in PATH ($(command -v bash)): the scripts need bash 4+ (on macOS: brew install bash)"
  fi
fi

for tool in openssl curl; do
  if command -v "$tool" >/dev/null 2>&1; then
    pass "$tool"
  else
    case "$tool" in
      openssl) problem "openssl is not installed (generate-secrets.sh needs it)" ;;
      curl)    problem "curl is not installed (health.sh needs it)" ;;
    esac
  fi
done

# --- Docker ------------------------------------------------------------------
docker_up=0
if ! command -v docker >/dev/null 2>&1; then
  problem "docker is not installed (Docker Engine ${MIN_DOCKER_MAJOR}+ needed)"
else
  if ! server_v="$(docker version --format '{{.Server.Version}}' 2>/dev/null)" || [ -z "$server_v" ]; then
    problem "cannot reach the Docker daemon: is it running, and is this user allowed to use it (docker group)?"
  else
    docker_up=1
    if ! read -r dmaj _ < <(major_minor "$server_v"); then
      problem "cannot tell the Docker Engine version ('$server_v'); ${MIN_DOCKER_MAJOR}+ is needed"
    elif [ "$dmaj" -ge "$MIN_DOCKER_MAJOR" ]; then
      pass "Docker Engine $server_v (${MIN_DOCKER_MAJOR}+ needed)"
    else
      problem "Docker Engine $server_v is too old: ${MIN_DOCKER_MAJOR}+ is needed"
    fi
  fi

  if ! compose_v="$(docker compose version --short 2>/dev/null)" || [ -z "$compose_v" ]; then
    problem "the docker compose plugin is missing (the standalone docker-compose v1 does not count): install docker-compose-plugin ${MIN_COMPOSE_MAJOR}.${MIN_COMPOSE_MINOR}+"
  elif ! read -r cmaj cmin < <(major_minor "$compose_v"); then
    problem "cannot tell the Docker Compose version ('$compose_v'); ${MIN_COMPOSE_MAJOR}.${MIN_COMPOSE_MINOR}+ is needed"
  elif [ "$cmaj" -gt "$MIN_COMPOSE_MAJOR" ] || { [ "$cmaj" -eq "$MIN_COMPOSE_MAJOR" ] && [ "$cmin" -ge "$MIN_COMPOSE_MINOR" ]; }; then
    pass "Docker Compose ${compose_v#v} (${MIN_COMPOSE_MAJOR}.${MIN_COMPOSE_MINOR}+ needed: the root compose uses include)"
  else
    problem "Docker Compose ${compose_v#v} is too old: ${MIN_COMPOSE_MAJOR}.${MIN_COMPOSE_MINOR}+ is needed (the root docker-compose.yml uses include)"
  fi
fi

# --- RAM and disk, as the Docker engine sees them -----------------------------
# The engine's view is what the containers get, also when it runs in a VM
# (Docker Desktop), where the host's own RAM and disk would mislead.
if [ "$docker_up" -eq 1 ]; then
  # One field per line, DockerRootDir last: a path may hold spaces.
  mem_bytes="" engine_host="" drivers="" secopts="" root_dir=""
  if info="$(docker info --format '{{.MemTotal}}{{"\n"}}{{.Name}}{{"\n"}}{{range .DriverStatus}}{{index . 1}} {{end}}{{"\n"}}{{range .SecurityOptions}}{{.}} {{end}}{{"\n"}}{{.DockerRootDir}}' 2>/dev/null)"; then
    { IFS= read -r mem_bytes; IFS= read -r engine_host; IFS= read -r drivers
      IFS= read -r secopts; IFS= read -r root_dir; } <<<"$info" || true
  fi

  if ! [[ "$mem_bytes" =~ ^[0-9]+$ ]]; then
    caution "RAM not checked: docker info did not report it (8 GB minimum, 16 GB comfortable)"
  else
    mib=$(( mem_bytes / 1048576 ))
    if [ "$mib" -lt "$MIN_RAM_MIB" ]; then
      problem "RAM $(gib "$mib"): below the 8 GB minimum (cold start runs Penpot's JVM, Cal.com and Plausible migrations at once)"
    elif [ "$mib" -lt "$OK_RAM_MIB" ]; then
      caution "RAM $(gib "$mib"): enough to start (8 GB minimum); 16 GB is comfortable for real use"
    else
      pass "RAM $(gib "$mib") (8 GB minimum, 16 GB comfortable)"
    fi
  fi

  # `df -P` of DIR -> DF_DEV DF_SIZE_KB DF_AVAIL_KB; 1 if DIR cannot be measured.
  # Columns: filesystem, 1024-blocks, used, available, capacity, mount.
  df_of() {
    local line
    line="$(df -Pk -- "$1" 2>/dev/null | tail -n 1)" || return 1
    read -r DF_DEV DF_SIZE_KB _ DF_AVAIL_KB _ <<<"$line" || true
    [[ "${DF_SIZE_KB:-}" =~ ^[0-9]+$ && "${DF_AVAIL_KB:-}" =~ ^[0-9]+$ ]]
  }
  judge_disk() {   # LABEL DIR SIZE_KB AVAIL_KB
    local size_gb=$(( $3 * 1024 / 1000000000 )) free_gb=$(( $4 * 1024 / 1000000000 ))
    local where="disk for $1 ($2): ${size_gb} GB, ${free_gb} GB free"
    if [ "$size_gb" -lt "$MIN_DISK_GB" ]; then
      problem "$where: the filesystem is below the ${MIN_DISK_GB} GB minimum (~27 GB of images, plus databases and backups)"
    elif [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
      problem "$where: under ${MIN_FREE_GB} GB free leaves no room for an image update or a backup"
    elif [ "$free_gb" -lt "$OK_FREE_GB" ]; then
      caution "$where: a first pull of every image needs ~27 GB (fine if they are already pulled)"
    else
      pass "$where (${MIN_DISK_GB}+ GB, ${OK_FREE_GB}+ GB free)"
    fi
  }

  this_host="$(uname -n 2>/dev/null || true)"
  if [ -n "$engine_host" ] && [ -n "$this_host" ] && [ "$engine_host" != "$this_host" ]; then
    caution "disk not checked: the Docker engine runs on '$engine_host', not on this machine ($this_host): Docker Desktop's VM or a remote engine needs ${MIN_DISK_GB}+ GB there"
  elif [ -z "$root_dir" ] || ! df_of "$root_dir"; then
    caution "disk not checked: cannot measure Docker's data directory${root_dir:+ ($root_dir)} from here (on Docker Desktop, give its VM ${MIN_DISK_GB}+ GB)"
  else
    root_dev="$DF_DEV $DF_SIZE_KB"
    judge_disk "Docker data" "$root_dir" "$DF_SIZE_KB" "$DF_AVAIL_KB"
    # Containerd image store on the system containerd: the images go to its
    # root. Judge it too when it is another filesystem.
    ctd_root="${DONALABS_CONTAINERD_ROOT:-/var/lib/containerd}"
    if [[ " $drivers" == *" io.containerd.snapshotter"* && " $secopts" != *" name=rootless"* ]] \
       && df_of "$ctd_root" && [ "$DF_DEV $DF_SIZE_KB" != "$root_dev" ]; then
      judge_disk "images" "$ctd_root" "$DF_SIZE_KB" "$DF_AVAIL_KB"
    fi
  fi
else
  caution "RAM and disk not checked: they are read from the Docker daemon"
fi

# --- host ports the services publish -----------------------------------------
# "container:variable:default" of every service that publishes one (the same as
# in services/*/docker-compose.yml; tests/preflight.test.sh compares them).
HOST_PORTS=(
  "donalabs-vaultwarden:VW_HOST_PORT:8200"
  "donalabs-calcom:CALCOM_HOST_PORT:3000"
  "donalabs-plausible:PLAUSIBLE_HOST_PORT:8210"
  "donalabs-penpot-frontend:PENPOT_HOST_PORT:9001"
  "donalabs-n8n:N8N_HOST_PORT:5678"
  "donalabs-open-webui:OPENWEBUI_HOST_PORT:3001"
)
PROC_NET="${DONALABS_PROC_NET:-/proc/net}"   # overridden by the tests

# host_port VAR DEFAULT: as Compose resolves ${VAR:-DEFAULT}: the shell (even
# empty) wins over .env, and an empty result means the default.
host_port() {
  local val=""
  if [ -n "${!1+x}" ]; then
    val="${!1}"
  elif [ -f "$ENV_FILE" ]; then
    val="$(env_get "$ENV_FILE" "$1")" || val=""
  fi
  printf '%s' "${val:-$2}"
}

# clashes LISTEN_ADDR BIND: a socket on LISTEN_ADDR (IPv4 or ::) stops one on
# BIND (IPv4).
clashes() {
  [ "$1" = "$2" ] || [ "$1" = 0.0.0.0 ] || [ "$1" = "::" ] || [ "$2" = 0.0.0.0 ]
}

# `docker ps` "NAME<TAB>PORTS" lines -> "NAME ADDR FIRST LAST" per published TCP
# port (or range). Docker's own [::] sockets are IPv6-only, so they are skipped.
published_ports() {
  local name ports entry
  while IFS=$'\t' read -r name ports; do
    while [ -n "$ports" ]; do
      entry="${ports%%, *}"
      if [ "$entry" = "$ports" ]; then ports=""; else ports="${ports#*, }"; fi
      [[ "$entry" =~ ^([0-9.]+):([0-9]+)(-([0-9]+))?-\>.*/tcp$ ]] || continue
      printf '%s %s %s %s\n' "$name" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}"
    done
  done
}

# Listening TCP sockets -> "ADDR PORT" lines (ADDR an IPv4 address or ::). The
# kernel prints addresses in hex, byte-swapped on the little-endian machines the
# images exist for; state 0A is LISTEN. Other IPv6 addresses never clash.
listening_ports() {
  local f loc st hex
  for f in "$PROC_NET/tcp" "$PROC_NET/tcp6"; do
    [ -r "$f" ] || continue   # no tcp6 when IPv6 is disabled
    while read -r _ loc _ st _; do
      [ "$st" = 0A ] || continue
      hex="${loc%:*}"
      if [ "$hex" = 00000000000000000000000000000000 ]; then
        printf ':: %d\n' "0x${loc#*:}"; continue
      fi
      hex="${hex#0000000000000000FFFF0000}"   # ::ffff:a.b.c.d
      [ "${#hex}" -eq 8 ] || continue
      printf '%d.%d.%d.%d %d\n' "0x${hex:6:2}" "0x${hex:4:2}" "0x${hex:2:2}" "0x${hex:0:2}" "0x${loc#*:}"
    done < "$f"
  done
}

bind="$(bind_addr)"
# What is already taken can be read only for a local engine and an IPv4 bind.
taken_known=0 published="" listening=""
if [ "$docker_up" -eq 0 ]; then
  caution "host ports: not checked whether they are free (needs the Docker daemon)"
elif [ -n "$engine_host" ] && [ -n "$this_host" ] && [ "$engine_host" != "$this_host" ]; then
  caution "host ports: not checked whether they are free: the Docker engine runs on '$engine_host', not on this machine"
elif ! [[ "$bind" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
  caution "host ports: not checked whether they are free: BIND_ADDR=$bind is not an IPv4 address"
elif ! ps_out="$(docker ps --format '{{.Names}}{{"\t"}}{{.Ports}}' 2>/dev/null)"; then
  caution "host ports: not checked whether they are free: docker ps failed"
elif [ ! -r "$PROC_NET/tcp" ]; then
  caution "host ports: not checked whether they are free: cannot read $PROC_NET/tcp"
else
  taken_known=1
  published="$(published_ports <<<"$ps_out")"
  listening="$(listening_ports)"
fi

port_var=()   # port number -> variable. Indexed, not `declare -A`: bash 3.2 must get to the summary
free="" own=""
for spec in "${HOST_PORTS[@]}"; do
  IFS=: read -r container var default <<<"$spec"
  port="$(host_port "$var" "$default")"
  if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$port" -gt 65535 ]; then
    problem "$var=$port is not a port number (1-65535)"; continue
  fi
  if [ -n "${port_var[$port]:-}" ]; then
    problem "$var and ${port_var[$port]} are both $port: change one of them in .env"; continue
  fi
  port_var[$port]="$var"
  [ "$taken_known" -eq 1 ] || continue

  # The containers publishing it: this service's own (own_addrs: where) or another.
  holder="" own_addrs=""
  while read -r name addr first last; do
    [ -n "$name" ] && [ "$port" -ge "$first" ] && [ "$port" -le "$last" ] && clashes "$addr" "$bind" || continue
    if [ "$name" = "$container" ]; then own_addrs+=" $addr "; else holder="$name"; break; fi
  done <<<"$published"
  if [ -n "$holder" ]; then
    problem "port $port ($var) is taken by the container '$holder': stop it, or set another $var in .env"; continue
  fi
  while read -r addr used; do
    [ "$used" = "$port" ] && clashes "$addr" "$bind" || continue
    # Its own container's sockets do not count (nor a [::] one, which can only
    # be IPv6-only next to it). One on another address does: BIND_ADDR changed
    # to 0.0.0.0 and a program holds the port on the LAN address.
    [ -z "$own_addrs" ] || [[ "$addr" != "::" && "$own_addrs" != *" $addr "* ]] || continue
    holder="$addr"; break
  done <<<"$listening"
  if [ -n "$holder" ]; then
    problem "port $port ($var) is taken by another program listening on $holder (see which: sudo ss -ltnp 'sport = :$port'): stop it, or set another $var in .env"; continue
  fi
  if [ -n "$own_addrs" ]; then own+=" $port"; else free+=" $port"; fi
done
[ -z "$free" ] || pass "host ports free on $bind:$free"
[ -z "$own" ] || pass "host ports already published by this stack:$own"

echo
if [ "$FAILS" -gt 0 ]; then
  err "preflight failed: $FAILS problem(s), $WARNS warning(s)"
  exit 1
fi
ok "preflight passed ($WARNS warning(s))"
