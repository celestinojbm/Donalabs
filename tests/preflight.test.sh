#!/usr/bin/env bash
# Tests for scripts/preflight.sh: each requirement passes, warns or fails at the
# documented thresholds, every problem is reported (not only the first), the
# exit status is 1 only when something failed, and the script stays read-only
# (no .env needed, no docker call beyond version/info).
#
# The script runs from a copy of scripts/ (no .env next to it) with a PATH that
# holds only stubs local to this test (docker, df, bash, openssl, curl) plus the
# two coreutils it needs (dirname, tail), so a tool can be "uninstalled" by
# deleting its stub.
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

mkdir -p "$WORK/repo/scripts" "$WORK/base"
cp "$REPO/scripts/preflight.sh" "$REPO/scripts/lib.sh" "$WORK/repo/scripts/"
for t in dirname tail; do ln -s "$(command -v "$t")" "$WORK/base/$t"; done

# --- stubs -------------------------------------------------------------------
# docker, driven by:
#   S_SERVER   `docker version --format {{.Server.Version}}`; empty = daemon down
#   S_COMPOSE  `docker compose version --short`; empty = plugin missing
#   S_INFO     `docker info --format ...` output; "FAIL" = exits 1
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
  info)    [ "\${S_INFO:-}" != FAIL ] || exit 1
           printf '%s\n' "\${S_INFO:-}" ;;
  *)       echo "stub docker: unexpected call: \$*" >&2; exit 99 ;;
esac
EOF
  # df -Pk DIR, driven by S_DF="SIZE_KB AVAIL_KB" or "FAIL".
  cat > "$WORK/bin/df" <<EOF
#!$REAL_BASH
printf '%s\n' "\$*" >> "$WORK/df.log"
[ "\${S_DF:-}" != FAIL ] || { echo "df: \${*: -1}: No such file or directory" >&2; exit 1; }
read -r size avail <<<"\${S_DF:-}"
echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
echo "/dev/sda1      \$size 1 \$avail 1% /"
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
# A healthy host: Docker 29, Compose 2.29, 16 GB RAM (15.6 GiB), 250 GB disk, 120 GB free.
healthy() {
  S_SERVER="29.1.3" S_COMPOSE="2.29.7" S_BASH=""
  S_INFO="$(( 156 * GIB / 10 )) /var/lib/docker"
  S_DF="$(( 250 * KB_PER_GB )) $(( 120 * KB_PER_GB ))"
}

OUT="" RC=0
run() {   # run preflight with the current S_* settings
  : > "$WORK/docker.log"; : > "$WORK/df.log"
  RC=0
  OUT="$(env -i PATH="$WORK/bin:$WORK/base" HOME="$WORK" \
           S_SERVER="$S_SERVER" S_COMPOSE="$S_COMPOSE" S_INFO="$S_INFO" S_DF="$S_DF" S_BASH="$S_BASH" \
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
  "preflight passed (0 warning(s))"
lacks "healthy host: no failure line" "✗"
if [ ! -e "$WORK/repo/.env" ] && ! has ".env"; then pass "needs no .env and creates none"
else fail "needs no .env and creates none" "$OUT"; fi
calls="$(sort -u "$WORK/docker.log" | tr '\n' '|')"
if [ "$calls" = "compose version --short|info --format {{.MemTotal}} {{.DockerRootDir}}|version --format {{.Server.Version}}|" ]; then
  pass "read-only: only docker version / compose version / info"
else fail "read-only: only docker version / compose version / info" "calls: $calls"; fi
if [ "$(cat "$WORK/df.log")" = "-Pk -- /var/lib/docker" ]; then pass "disk is measured where Docker keeps its data"
else fail "disk is measured where Docker keeps its data" "df: $(cat "$WORK/df.log")"; fi
healthy; S_INFO="$(( 16 * GIB )) /srv/docker data"; run
expect "a DockerRootDir with a space is measured whole" 0 "(/srv/docker data)"
if [ "$(cat "$WORK/df.log")" = "-Pk -- /srv/docker data" ]; then pass "df gets the whole path"
else fail "df gets the whole path" "df: $(cat "$WORK/df.log")"; fi

# --- bash, openssl, curl -------------------------------------------------------
healthy; S_BASH="3.2"; run
expect "bash 3.2 in PATH fails" 1 "✗ bash 3.2 in PATH" "need bash 4+" "brew install bash"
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
healthy; S_INFO="$(( 69 * GIB / 10 )) /var/lib/docker"; run
expect "6.9 GiB RAM fails" 1 "✗ RAM 6.9 GiB: below the 8 GB minimum"
healthy; S_INFO="$(( 7 * GIB )) /var/lib/docker"; run
expect "7.0 GiB RAM warns, does not fail" 0 "! RAM 7.0 GiB: enough to start" "preflight passed (1 warning(s))"
healthy; S_INFO="8161000000 /var/lib/docker"; run      # what an 8 GB machine reports
expect "an 8 GB machine (7.6 GiB) warns, does not fail" 0 "! RAM 7.6 GiB: enough to start"
healthy; S_INFO="$(( 15 * GIB - 1 )) /var/lib/docker"; run
expect "just under 15 GiB RAM warns" 0 "! RAM" "enough to start"
healthy; S_INFO="$(( 15 * GIB )) /var/lib/docker"; run
expect "15 GiB RAM passes" 0 "✓ RAM 15.0 GiB"
healthy; S_INFO="FAIL"; run
expect "docker info failing: RAM and disk warn, not fail" 0 "! RAM not checked" "! disk not checked"
healthy; S_INFO=" /var/lib/docker"; run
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
healthy; S_INFO="$(( 16 * GIB ))"; run
expect "no DockerRootDir: disk warns" 0 "! disk not checked"
if [ ! -s "$WORK/df.log" ]; then pass "no DockerRootDir: df not run"
else fail "no DockerRootDir: df not run" "$(cat "$WORK/df.log")"; fi

# --- several problems at once ----------------------------------------------------
rm "$WORK/bin/openssl"
S_SERVER="23.0.0" S_COMPOSE="2.17.0" S_BASH="3.2"
S_INFO="$(( 4 * GIB )) /var/lib/docker"
S_DF="$(( 40 * KB_PER_GB )) $(( 35 * KB_PER_GB ))"
run
expect "every problem is reported, with the count" 1 \
  "✗ bash 3.2" "✗ openssl" "✗ Docker Engine 23.0.0" "✗ Docker Compose 2.17.0" "✗ RAM 4.0 GiB" \
  "below the 60 GB minimum" "preflight failed: 6 problem(s), 0 warning(s)"
mkstubs

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
