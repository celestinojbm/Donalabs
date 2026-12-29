#!/usr/bin/env bash
# Tests for scripts/preflight.sh: each requirement passes, warns or fails at the
# documented thresholds, every problem is reported (not only the first), the
# exit status is 1 only when something failed, and the script stays read-only
# (no .env needed, no docker call beyond version/info/ps).
#
# The script runs from a copy of scripts/ (no .env next to it) with a PATH that
# holds only stubs local to this test (docker, df, uname, bash, openssl, curl)
# plus the two coreutils it needs (dirname, tail), so a tool can be
# "uninstalled" by deleting its stub.
#
#   bash tests/preflight.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
REAL_BASH="$(command -v bash)"

echo "preflight.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

CTD="$WORK/containerd root"   # DONALABS_CONTAINERD_ROOT for every run
mkdir -p "$WORK/repo/scripts" "$WORK/base"
cp "$REPO/scripts/preflight.sh" "$REPO/scripts/lib.sh" "$WORK/repo/scripts/"
for t in dirname tail; do ln -s "$(command -v "$t")" "$WORK/base/$t"; done

# --- stubs -------------------------------------------------------------------
# docker, driven by:
#   S_SERVER   `docker version --format {{.Server.Version}}`; empty = daemon down
#   S_COMPOSE  `docker compose version --short`; empty = plugin missing
#   S_INFO     `docker info --format ...` output (see info()); "FAIL" = exits 1
#   S_PS       `docker ps --format NAME<TAB>PORTS` output; "FAIL" = exits 1
# Every call is appended to $WORK/docker.log.
mkstubs() {
  rm -rf "${WORK:?}/bin"; mkdir -p "$WORK/bin"
  cat > "$WORK/bin/docker" <<EOF
#!$REAL_BASH
printf '%s\n' "\$*" >> "$WORK/docker.log"
case "\$1" in
  version) [ -n "\${S_SERVER:-}" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
           printf '%s\n' "\$S_SERVER" ;;
  compose) [ -n "\${S_COMPOSE:-}" ] || { echo "docker: 'compose' is not a docker command." >&2; exit 1; }
           printf '%s\n' "\$S_COMPOSE" ;;
  ps)      [ "\${S_PS:-}" != FAIL ] || exit 1
           printf '%s' "\${S_PS:-}" ;;
  info)    [ "\${S_INFO:-}" != FAIL ] || exit 1
           printf '%s\n' "\${S_INFO:-}" ;;
  *)       echo "stub docker: unexpected call: \$*" >&2; exit 99 ;;
esac
EOF
  # df -Pk DIR, driven by S_DF="SIZE_KB AVAIL_KB" or "FAIL" (no such dir). For
  # the containerd root, by S_DF_CTD the same way: "" = the same filesystem as
  # S_DF, any other value = another filesystem (/dev/sdb1).
  cat > "$WORK/bin/df" <<EOF
#!$REAL_BASH
printf '%s\n' "\$*" >> "$WORK/df.log"
dev=/dev/sda1 spec="\${S_DF:-}"
if [ "\${*: -1}" = "$CTD" ] && [ -n "\${S_DF_CTD:-}" ]; then dev=/dev/sdb1 spec="\$S_DF_CTD"; fi
[ "\$spec" != FAIL ] || { echo "df: \${*: -1}: No such file or directory" >&2; exit 1; }
read -r size avail <<<"\$spec"
echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
echo "\$dev      \$size 1 \$avail 1% /"
EOF
  # uname -n: this machine's hostname, S_HOST.
  cat > "$WORK/bin/uname" <<EOF
#!$REAL_BASH
[ "\$1" = -n ] && printf '%s\n' "\$S_HOST"
EOF
  # bash in PATH, driven by S_BASH ("" = the real one, else the version it reports).
  cat > "$WORK/bin/bash" <<EOF
#!$REAL_BASH
if [ -n "\${S_BASH:-}" ]; then printf '%s' "\$S_BASH"; exit 0; fi
exec "$REAL_BASH" "\$@"
EOF
  printf '#!%s\nexit 0\n' "$REAL_BASH" > "$WORK/bin/openssl"
  printf '#!%s\nexit 0\n' "$REAL_BASH" > "$WORK/bin/curl"
  chmod +x "$WORK/bin/"*
}

GIB=1073741824
KB_PER_GB=976563   # 10^9 bytes in KiB, rounded up
# info MEM_BYTES ROOT_DIR [ENGINE_HOST [DRIVER_STATUS [SECURITY_OPTIONS]]]: what
# `docker info --format` prints, one field per line. ENGINE_HOST defaults to
# this machine (a local engine), DRIVER_STATUS to the classic overlay2 store.
info() {
  printf '%s\n%s\n%s\n%s\n%s' "$1" "${3-$S_HOST}" "${4-extfs true false }" \
    "${5-name=seccomp,profile=builtin }" "$2"
}
SNAP="io.containerd.snapshotter.v1 "   # DriverStatus of the containerd image store
# A healthy host: Docker 29, Compose 2.29, 16 GB RAM (15.6 GiB), 250 GB disk, 120 GB free.
healthy() {
  S_SERVER="29.1.3" S_COMPOSE="2.29.7" S_BASH="" S_HOST="optiplex"
  S_INFO="$(info "$(( 156 * GIB / 10 ))" /var/lib/docker)"
  S_DF="$(( 250 * KB_PER_GB )) $(( 120 * KB_PER_GB ))" S_DF_CTD=""
  S_PS="" SHELL_VARS=(); listen
}

# listen [ADDR:PORT...]: the machine's listening sockets, written the way the
# kernel does (/proc/net/tcp and tcp6). ADDR is IPv4, ::, ::1 or ::ffff:IPv4.
# An ESTABLISHED connection from port 3000 is always there: it takes nothing.
PROC="$WORK/proc"; mkdir -p "$PROC"
listen() {
  local s addr port a b c d le f
  local head="  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode"
  printf '%s\n' "$head" "   0: 0100007F:0BB8 0100007F:D431 01 00000000:00000000 00:00000000 00000000     0        0 1 1 0 20" > "$PROC/tcp"
  printf '%s\n' "$head" > "$PROC/tcp6"
  for s in "$@"; do
    addr="${s%:*}" port="$(printf '%04X' "${s##*:}")" f="$PROC/tcp6"
    case "$addr" in
      ::)  le=00000000000000000000000000000000 ;;
      ::1) le=00000000000000000000000001000000 ;;
      *)   IFS=. read -r a b c d <<<"${addr#::ffff:}"
           le="$(printf '%02X%02X%02X%02X' "$d" "$c" "$b" "$a")"
           case "$addr" in ::ffff:*) le="0000000000000000FFFF0000$le" ;; *) f="$PROC/tcp" ;; esac ;;
    esac
    printf '%4d: %s:%s 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 9 1 0 100\n' 1 "$le" "$port" >> "$f"
  done
}

OUT="" RC=0
run() {   # run preflight with the current S_* settings
  : > "$WORK/docker.log"; : > "$WORK/df.log"
  RC=0
  OUT="$(env -i PATH="$WORK/bin:$WORK/base" HOME="$WORK" DONALABS_CONTAINERD_ROOT="$CTD" \
           DONALABS_PROC_NET="$PROC" S_PS="$S_PS" "${SHELL_VARS[@]+"${SHELL_VARS[@]}"}" \
           S_SERVER="$S_SERVER" S_COMPOSE="$S_COMPOSE" S_INFO="$S_INFO" S_DF="$S_DF" \
           S_DF_CTD="$S_DF_CTD" S_BASH="$S_BASH" S_HOST="$S_HOST" \
           "$REAL_BASH" "$WORK/repo/scripts/preflight.sh" 2>&1)" || RC=$?
}

has()    { [[ "$OUT" == *"$1"* ]]; }
expect() { # NAME RC [TEXT...]: exit status RC and every TEXT in the output
  local name="$1" want="$2" t; shift 2
  if [ "$RC" -ne "$want" ]; then fail "$name" "exit $RC, wanted $want; output:"$'\n'"$OUT"; return; fi
  for t in "$@"; do
    has "$t" || { fail "$name" "missing '$t' in:"$'\n'"$OUT"; return; }
  done
  pass "$name"
}
lacks() { # NAME TEXT: TEXT not in the output
  if has "$2"; then fail "$1" "unexpected '$2' in:"$'\n'"$OUT"; else pass "$1"; fi
}

mkstubs

# --- a healthy host ------------------------------------------------------------
healthy; run
expect "healthy host passes" 0 \
  "✓ bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]} (4+ needed)" "✓ openssl" "✓ curl" \
  "✓ Docker Engine 29.1.3 (24+ needed)" "✓ Docker Compose 2.29.7 (2.20+ needed" \
  "✓ RAM 15.6 GiB (8 GB minimum, 16 GB comfortable)" \
  "✓ disk for Docker data (/var/lib/docker): 250 GB, 120 GB free" \
  "✓ host ports free on 127.0.0.1: 8200 3000 8210 9001 5678 3001" \
  "preflight passed (0 warning(s))"
lacks "healthy host: no failure line" "✗"
if [ ! -e "$WORK/repo/.env" ] && ! has ".env"; then pass "needs no .env and creates none"
else fail "needs no .env and creates none" "$OUT"; fi
calls="$(sort -u "$WORK/docker.log" | tr '\n' '|')"
want_info='info --format {{.MemTotal}}{{"\n"}}{{.Name}}{{"\n"}}{{range .DriverStatus}}{{index . 1}} {{end}}{{"\n"}}{{range .SecurityOptions}}{{.}} {{end}}{{"\n"}}{{.DockerRootDir}}'
want_ps='ps --format {{.Names}}{{"\t"}}{{.Ports}}'
if [ "$calls" = "compose version --short|$want_info|$want_ps|version --format {{.Server.Version}}|" ]; then
  pass "read-only: only docker version / compose version / info / ps"
else fail "read-only: only docker version / compose version / info / ps" "calls: $calls"; fi
if [ "$(cat "$WORK/df.log")" = "-Pk -- /var/lib/docker" ]; then pass "disk is measured where Docker keeps its data"
else fail "disk is measured where Docker keeps its data" "df: $(cat "$WORK/df.log")"; fi
healthy; S_INFO="$(info "$(( 16 * GIB ))" "/srv/docker data")"; run
expect "a DockerRootDir with a space is measured whole" 0 "(/srv/docker data)"
if [ "$(cat "$WORK/df.log")" = "-Pk -- /srv/docker data" ]; then pass "df gets the whole path"
else fail "df gets the whole path" "df: $(cat "$WORK/df.log")"; fi

# --- bash, openssl, curl -------------------------------------------------------
healthy; S_BASH="3.2"; run
expect "bash 3.2 in PATH fails" 1 "✗ bash 3.2 in PATH" "need bash 4+" "brew install bash"
# On macOS that bash 3.2 also runs preflight.sh itself: it has to get to the
# summary without what bash 4 added. BASH_ENV takes those builtins away.
cat > "$WORK/bash32.sh" <<'EOF'
declare()   { case " $* " in *" -A "*) echo "declare: -A: invalid option" >&2; return 2 ;; esac; builtin declare "$@"; }
mapfile()   { echo "mapfile: command not found" >&2; return 127; }
readarray() { mapfile; }
EOF
healthy; S_BASH="3.2"; SHELL_VARS=("BASH_ENV=$WORK/bash32.sh" VW_HOST_PORT=3000); run
expect "run by bash 3.2 itself: every check and the summary are printed" 1 \
  "✗ bash 3.2 in PATH" "CALCOM_HOST_PORT and VW_HOST_PORT are both 3000" "host ports free on" "preflight failed: 2 problem(s)"
lacks "run by bash 3.2 itself: no shell error" "invalid option"
healthy; S_BASH="4.0"; run
expect "bash 4.0 passes" 0 "✓ bash 4.0 (4+ needed)"
healthy; S_BASH="garbage"; run
expect "unreadable bash version fails" 1 "cannot tell the version of the bash in PATH"
for t in openssl curl; do
  rm "$WORK/bin/$t"; healthy; run
  expect "missing $t fails" 1 "✗ $t is not installed"
  mkstubs
done
rm "$WORK/bin/bash"; healthy; run
expect "no bash in PATH fails" 1 "✗ bash is not in PATH"
mkstubs

# --- Docker Engine -------------------------------------------------------------
rm "$WORK/bin/docker"; healthy; run
expect "docker not installed fails" 1 "✗ docker is not installed" "RAM and disk not checked"
mkstubs
healthy; S_SERVER=""; run
expect "daemon unreachable fails" 1 "✗ cannot reach the Docker daemon" "docker group" "RAM and disk not checked"
if grep -q '^info' "$WORK/docker.log"; then fail "daemon unreachable: no docker info" "$(cat "$WORK/docker.log")"
else pass "daemon unreachable: no docker info"; fi
for v in 23.0.6 20.10.24+dfsg1 1.13.1; do
  healthy; S_SERVER="$v"; run
  expect "Docker Engine $v fails" 1 "✗ Docker Engine $v is too old: 24+ is needed"
done
for v in 24.0.0 24.0.7 29.9.3 100.0.0; do
  healthy; S_SERVER="$v"; run
  expect "Docker Engine $v passes" 0 "✓ Docker Engine $v"
done
healthy; S_SERVER="dev"; run
expect "unparsable engine version fails" 1 "cannot tell the Docker Engine version ('dev')"

# --- Docker Compose ------------------------------------------------------------
healthy; S_COMPOSE=""; run
expect "compose plugin missing fails" 1 "✗ the docker compose plugin is missing" "docker-compose v1 does not count"
for v in 2.19.1 v2.19.1 2.0.0 1.29.2; do
  healthy; S_COMPOSE="$v"; run
  expect "Compose $v fails" 1 "✗ Docker Compose ${v#v} is too old: 2.20+ is needed" "include"
done
for v in 2.20.0 v2.20.2 2.29.7-desktop.1 5.1.1 3.0.0; do
  healthy; S_COMPOSE="$v"; run
  expect "Compose $v passes" 0 "✓ Docker Compose ${v#v} (2.20+ needed"
done
healthy; S_COMPOSE="2.x"; run
expect "unparsable compose version fails" 1 "cannot tell the Docker Compose version ('2.x')"

# --- RAM -----------------------------------------------------------------------
healthy; S_INFO="$(info "$(( 69 * GIB / 10 ))" /var/lib/docker)"; run
expect "6.9 GiB RAM fails" 1 "✗ RAM 6.9 GiB: below the 8 GB minimum"
healthy; S_INFO="$(info "$(( 7 * GIB ))" /var/lib/docker)"; run
expect "7.0 GiB RAM warns, does not fail" 0 "! RAM 7.0 GiB: enough to start" "preflight passed (1 warning(s))"
healthy; S_INFO="$(info "8161000000" /var/lib/docker)"; run      # what an 8 GB machine reports
expect "an 8 GB machine (7.6 GiB) warns, does not fail" 0 "! RAM 7.6 GiB: enough to start"
healthy; S_INFO="$(info "$(( 15 * GIB - 1 ))" /var/lib/docker)"; run
expect "just under 15 GiB RAM warns" 0 "! RAM" "enough to start"
healthy; S_INFO="$(info "$(( 15 * GIB ))" /var/lib/docker)"; run
expect "15 GiB RAM passes" 0 "✓ RAM 15.0 GiB"
healthy; S_INFO="FAIL"; run
expect "docker info failing: RAM and disk warn, not fail" 0 "! RAM not checked" "! disk not checked"
healthy; S_INFO="$(info "" /var/lib/docker)"; run
expect "no MemTotal: RAM warns" 0 "! RAM not checked"

# --- disk ----------------------------------------------------------------------
healthy; S_DF="$(( 59 * KB_PER_GB )) $(( 50 * KB_PER_GB ))"; run
expect "59 GB filesystem fails even with free space" 1 "✗ disk for Docker data (/var/lib/docker): 59 GB, 50 GB free" "below the 60 GB minimum"
healthy; S_DF="$(( 30 * KB_PER_GB )) $(( 29 * KB_PER_GB ))"; run
expect "the old README's ~30 GB disk fails" 1 "below the 60 GB minimum"
healthy; S_DF="$(( 60 * KB_PER_GB )) $(( 40 * KB_PER_GB ))"; run
expect "60 GB filesystem passes" 0 "✓ disk for Docker data (/var/lib/docker): 60 GB, 40 GB free"
healthy; S_DF="$(( 252 * KB_PER_GB )) $(( 18 * KB_PER_GB / 10 ))"; run
expect "§8's 1.8 GB free on a big disk fails" 1 "252 GB, 1 GB free: under 10 GB free"
healthy; S_DF="$(( 250 * KB_PER_GB )) $(( 10 * KB_PER_GB ))"; run
expect "10 GB free warns" 0 "! disk for Docker data (/var/lib/docker): 250 GB, 10 GB free: a first pull"
healthy; S_DF="$(( 250 * KB_PER_GB )) $(( 29 * KB_PER_GB ))"; run
expect "29 GB free warns" 0 "29 GB free: a first pull of every image needs ~27 GB"
healthy; S_DF="$(( 250 * KB_PER_GB )) $(( 30 * KB_PER_GB ))"; run
expect "30 GB free passes" 0 "✓ disk for Docker data (/var/lib/docker): 250 GB, 30 GB free"
healthy; S_DF="FAIL"; run
expect "unmeasurable data dir (Docker Desktop) warns" 0 "! disk not checked" "(/var/lib/docker)" "Docker Desktop"
healthy; S_INFO="$(info "$(( 16 * GIB ))" "")"; run
expect "no DockerRootDir: disk warns" 0 "! disk not checked"
if [ ! -s "$WORK/df.log" ]; then pass "no DockerRootDir: df not run"
else fail "no DockerRootDir: df not run" "$(cat "$WORK/df.log")"; fi

# --- where Docker really writes: containerd image store, VMs, remote engines -----
# Docker 29+ defaults to the containerd image store. With the stock
# docker.service (dockerd --containerd=/run/containerd/containerd.sock) images
# land in containerd's root, /var/lib/containerd, not in DockerRootDir
# (checked on Engine 29.9.3: a 60 MB image grew /var/lib/containerd by 230 MB
# and /var/lib/docker by 44 KB).
healthy; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker optiplex "$SNAP")"
S_DF_CTD="$(( 40 * KB_PER_GB )) $(( 30 * KB_PER_GB ))"; run
expect "containerd store: images on a 40 GB filesystem fail although Docker's 250 GB passes" 1 \
  "✓ disk for Docker data (/var/lib/docker): 250 GB, 120 GB free" \
  "✗ disk for images ($CTD): 40 GB, 30 GB free: the filesystem is below the 60 GB minimum"
healthy; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker optiplex "$SNAP")"
S_DF_CTD="$(( 250 * KB_PER_GB )) $(( 5 * KB_PER_GB ))"; run
expect "containerd store: 5 GB free where the images go fails" 1 \
  "✗ disk for images ($CTD): 250 GB, 5 GB free: under 10 GB free"
healthy; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker optiplex "$SNAP")"; run
expect "containerd store on Docker's filesystem: passes" 0 "✓ disk for Docker data (/var/lib/docker)"
lacks "containerd store on Docker's filesystem: one disk line" "disk for images"
if [ "$(cat "$WORK/df.log")" = "-Pk -- /var/lib/docker"$'\n'"-Pk -- $CTD" ]; then pass "containerd store: both directories measured"
else fail "containerd store: both directories measured" "df: $(cat "$WORK/df.log")"; fi
healthy; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker optiplex "$SNAP")"; S_DF_CTD="FAIL"; run
expect "containerd store, no containerd root here (dockerd's own containerd): passes" 0 "✓ disk for Docker data"
lacks "no containerd root: no images line" "disk for images"
healthy; S_DF_CTD="$(( 40 * KB_PER_GB )) $(( 30 * KB_PER_GB ))"; run
expect "classic overlay2 store: the containerd root is not judged" 0 "✓ disk for Docker data"
if [ "$(cat "$WORK/df.log")" = "-Pk -- /var/lib/docker" ]; then pass "classic store: only DockerRootDir measured"
else fail "classic store: only DockerRootDir measured" "df: $(cat "$WORK/df.log")"; fi
healthy; S_INFO="$(info "$(( 16 * GIB ))" /home/u/.local/share/docker optiplex "$SNAP" "name=seccomp,profile=builtin name=rootless ")"
S_DF_CTD="$(( 40 * KB_PER_GB )) $(( 30 * KB_PER_GB ))"; run
expect "rootless engine: the system containerd root is not judged" 0 "✓ disk for Docker data (/home/u/.local/share/docker)"
# Docker Desktop's VM, or `docker context use` / DOCKER_HOST pointing at
# another machine: DockerRootDir is a path over there, and a same-named
# directory here (Docker Engine installed next to Desktop, a Linux laptop) is
# the wrong disk.
for h in docker-desktop optiplex-remote; do
  healthy; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker "$h")"; run
  expect "engine on another machine ($h): disk warns, RAM still checked" 0 \
    "! disk not checked: the Docker engine runs on '$h', not on this machine" "Docker Desktop" "✓ RAM 16.0 GiB"
  if [ ! -s "$WORK/df.log" ]; then pass "engine on $h: df not run"
  else fail "engine on $h: df not run" "df: $(cat "$WORK/df.log")"; fi
done
rm "$WORK/bin/uname"; healthy; run
expect "no uname: the engine is taken as local and its disk is measured" 0 "✓ disk for Docker data"
mkstubs

# --- host ports ------------------------------------------------------------------
ENVF="$WORK/repo/.env"
# The script's list against what the compose files publish. Services behind a
# profile (yt-dlp, the task router) do not start with ./start.sh, so their ports
# are not in it.
want="$(sed -n '/^HOST_PORTS=(/,/^)/s/^ *"\(.*\)"$/\1/p' "$REPO/scripts/preflight.sh" | sort)"
got="$(awk '
  function flush() { if (!gated) printf "%s", ports; ports = ""; gated = 0 }
  FNR == 1 || /^  [^ #]/ || /^[^ #]/ { flush() }
  /^    container_name:/ { name = $2 }
  /^    profiles:/ { gated = 1 }
  /\$\{BIND_ADDR:-127.0.0.1\}:/ { split($0, p, /[{}]/); sub(/:-/, ":", p[4]); ports = ports name ":" p[4] "\n" }
  END { flush() }
' "$REPO"/services/*/docker-compose.yml | sort)"
if [ -n "$want" ] && [ "$want" = "$got" ]; then pass "the port list matches services/*/docker-compose.yml"
else fail "the port list matches services/*/docker-compose.yml" "script: $want"$'\n'"compose: $got"; fi

for l in 127.0.0.1:3000 0.0.0.0:3000 :::3000 ::ffff:127.0.0.1:3000 ::ffff:0.0.0.0:3000; do
  healthy; listen "$l"; run
  expect "a program on $l takes 127.0.0.1:3000" 1 "✗ port 3000 (CALCOM_HOST_PORT) is taken by another program" \
    "sport = :3000" "set another CALCOM_HOST_PORT in .env" "✓ host ports free on 127.0.0.1: 8200 8210 9001 5678 3001" \
    "1 problem(s), 0 warning(s)"
done
healthy; listen 192.168.1.5:3000 ::1:3000 127.0.0.53:3000 127.0.0.1:30000; run
expect "listeners on other addresses or ports do not take 127.0.0.1:3000" 0 "free on 127.0.0.1: 8200 3000 8210"
healthy; listen 192.168.1.5:3000; SHELL_VARS=(BIND_ADDR=0.0.0.0); run
expect "BIND_ADDR=0.0.0.0 needs the port on every address" 1 "port 3000 (CALCOM_HOST_PORT)" "listening on 192.168.1.5" "free on 0.0.0.0:"
healthy; listen ::1:3000; SHELL_VARS=(BIND_ADDR=0.0.0.0); run
expect "an IPv6 loopback listener does not clash with 0.0.0.0" 0 "free on 0.0.0.0: 8200 3000"
healthy; listen 127.0.0.1:3000 127.0.0.1:5678; run
expect "every taken port is reported" 1 "port 3000 (" "port 5678 (N8N_HOST_PORT)" "2 problem(s)"

# The stack already up: Docker's proxy listens on its ports, and that is fine.
healthy; listen 127.0.0.1:3000 127.0.0.1:8200
S_PS=$'donalabs-calcom\t127.0.0.1:3000->3000/tcp\ndonalabs-calcom-db\t5432/tcp\ndonalabs-vaultwarden\t127.0.0.1:8200->80/tcp\n'; run
expect "ports of this stack's own containers are fine" 0 \
  "free on 127.0.0.1: 8210 9001 5678 3001" "✓ host ports already published by this stack: 8200 3000"
healthy; listen 0.0.0.0:3000
S_PS=$'donalabs-calcom\t0.0.0.0:3000->3000/tcp, [::]:3000->3000/tcp\n'; run
expect "still its own after BIND_ADDR changed" 0 "already published by this stack: 3000"
for S_PS2 in $'donalabs-calcom\t127.0.0.1:3000->3000/tcp\nweb\t192.168.1.5:3000->80/tcp\n' \
             $'web\t192.168.1.5:3000->80/tcp\ndonalabs-calcom\t127.0.0.1:3000->3000/tcp\n'; do
  healthy; S_PS="$S_PS2"; SHELL_VARS=(BIND_ADDR=0.0.0.0); run
  expect "its own container does not hide another one in the way of 0.0.0.0" 1 "port 3000 (CALCOM_HOST_PORT) is taken by the container 'web'"
done
# The same with a program instead of a container (checked on Engine 29.10:
# recreating the container on 0.0.0.0 fails with "address already in use").
healthy; listen 127.0.0.1:3000 192.168.1.5:3000; SHELL_VARS=(BIND_ADDR=0.0.0.0)
S_PS=$'donalabs-calcom\t127.0.0.1:3000->3000/tcp\n'; run
expect "its own container does not hide a program in the way of 0.0.0.0" 1 \
  "port 3000 (CALCOM_HOST_PORT) is taken by another program listening on 192.168.1.5" "1 problem(s)"
lacks "a port in the way is not also called published" "already published"
healthy; listen 127.0.0.1:3000 :::3000; SHELL_VARS=(BIND_ADDR=0.0.0.0)
S_PS=$'donalabs-calcom\t127.0.0.1:3000->3000/tcp, [::1]:3000->3000/tcp\n'; run
expect "its own container alone is not in the way of 0.0.0.0" 0 "already published by this stack: 3000"
healthy; listen 0.0.0.0:3000 :::3000
S_PS=$'donalabs-calcom\t0.0.0.0:3000->3000/tcp, [::]:3000->3000/tcp\n'; run
expect "its own container's [::] socket is not another program" 0 "already published by this stack: 3000"
# With "userland-proxy": false nothing listens: only docker ps knows.
for p in '0.0.0.0:9001->9001/tcp, [::]:9001->9001/tcp' '443/udp, 127.0.0.1:9000-9001->9000-9001/tcp'; do
  healthy; S_PS=$'donalabs-minio\t'"$p"$'\n'; run
  expect "another container publishing $p" 1 "✗ port 9001 (PENPOT_HOST_PORT) is taken by the container 'donalabs-minio'" "1 problem(s)"
done
healthy; S_PS=$'donalabs-calcom\t127.0.0.1:3001->3000/tcp\n'; run
expect "another service of this stack on the port is named" 1 "port 3001 (OPENWEBUI_HOST_PORT) is taken by the container 'donalabs-calcom'"
healthy; S_PS=$'web\t9001/tcp, 127.0.0.1:9001->53/udp, 192.168.1.5:9001->80/tcp\n'; run
expect "unpublished, UDP or other-address ports do not clash" 0 "free on 127.0.0.1: 8200 3000 8210 9001"

# Values: shell over .env over default, .env read as Compose does.
printf 'export CALCOM_HOST_PORT="3100"\r\nN8N_HOST_PORT=5700\nVW_HOST_PORT=\nVW_ADMIN_TOKEN=s3cret\n' > "$ENVF"
healthy; listen 127.0.0.1:3000 127.0.0.1:5678; SHELL_VARS=(N8N_HOST_PORT=5800 PENPOT_HOST_PORT=); run
expect "ports come from the shell, then .env, then the defaults" 0 "free on 127.0.0.1: 8200 3100 8210 9001 5800 3001"
lacks "no .env value but the ports is printed" "s3cret"
printf 'BIND_ADDR=192.168.1.5\n' > "$ENVF"
healthy; listen 127.0.0.1:3000; run
expect "BIND_ADDR comes from .env" 0 "free on 192.168.1.5: 8200 3000"
printf 'OPENWEBUI_HOST_PORT=3000\n' > "$ENVF"; healthy; run
expect "two services on one port fail" 1 "✗ OPENWEBUI_HOST_PORT and CALCOM_HOST_PORT are both 3000"
rm "$ENVF"
for v in 0 65536 99999 -1 08200 http 3000-3005 '80 81'; do
  healthy; SHELL_VARS=("VW_HOST_PORT=$v"); run
  expect "VW_HOST_PORT='$v' fails" 1 "✗ VW_HOST_PORT=$v is not a port number (1-65535)" "1 problem(s)"
done
healthy; SHELL_VARS=(VW_HOST_PORT=65535); run
expect "port 65535 is valid" 0 "free on 127.0.0.1: 65535"

# When what is taken cannot be known: a warning, and the values are still checked.
healthy; listen 127.0.0.1:3000; S_PS=FAIL; run
expect "docker ps failing warns" 0 "! host ports: not checked whether they are free: docker ps failed" "(1 warning(s))"
lacks "docker ps failing: nothing is called free" "ports free on"
healthy; rm "$PROC/tcp"; run
expect "no /proc/net/tcp warns" 0 "cannot read $PROC/tcp"
healthy; rm "$PROC/tcp6"; run
expect "no /proc/net/tcp6 (IPv6 disabled) is fine" 0 "host ports free on" "(0 warning(s))"
healthy; SHELL_VARS=("BIND_ADDR=[::1]"); run
expect "an IPv6 BIND_ADDR warns" 0 "BIND_ADDR=[::1] is not an IPv4 address"
healthy; listen 127.0.0.1:3000; S_INFO="$(info "$(( 16 * GIB ))" /var/lib/docker docker-desktop)"
SHELL_VARS=(VW_HOST_PORT=nope); run
expect "engine on another machine: this one's ports are not judged, bad values are" 1 \
  "host ports: not checked whether they are free: the Docker engine runs on 'docker-desktop'" "VW_HOST_PORT=nope" "1 problem(s)"
healthy; listen 127.0.0.1:3000; S_SERVER=""; run
expect "daemon down: ports not judged" 1 "host ports: not checked whether they are free (needs the Docker daemon)" "1 problem(s)"

# --- several problems at once ----------------------------------------------------
rm "$WORK/bin/openssl"; healthy
S_SERVER="23.0.0" S_COMPOSE="2.17.0" S_BASH="3.2" S_HOST="optiplex" S_DF_CTD=""
S_INFO="$(info "$(( 4 * GIB ))" /var/lib/docker)"
S_DF="$(( 40 * KB_PER_GB )) $(( 35 * KB_PER_GB ))"
run
expect "every problem is reported, with the count" 1 \
  "✗ bash 3.2" "✗ openssl" "✗ Docker Engine 23.0.0" "✗ Docker Compose 2.17.0" "✗ RAM 4.0 GiB" \
  "below the 60 GB minimum" "preflight failed: 6 problem(s), 0 warning(s)"
mkstubs

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
