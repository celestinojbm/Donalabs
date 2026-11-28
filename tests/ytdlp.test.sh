#!/usr/bin/env bash
# Tests for services/ytdlp/ytdlp.sh, the safe yt-dlp wrapper:
#   * its guardrails (only http(s) URLs, passed after `--`, --ignore-config on
#     every run, no flag pass-through, cookies mounted read-only),
#   * where its settings come from: shell environment, then the repo's .env,
#     then the default (bumping YTDLP_VERSION in .env must change the image the
#     wrapper builds and runs, since that is how a yt-dlp CVE fix is picked up),
#   * that the download directory is always mounted by absolute path,
#   * that `help` prints the header and no code.
#
# Docker is a stub local to this test that records each call's argv (one
# argument per line) and never runs anything.
#
#   bash tests/ytdlp.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "ytdlp.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
not() { ! "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- sandbox -----------------------------------------------------------------
# A copy of the repo layout the wrapper relies on (it sources ../../scripts/lib.sh
# and reads the .env next to scripts/), so the real .env is never read.
new_sandbox() {
  SB="$WORK/sb.$RANDOM$RANDOM"
  mkdir -p "$SB/scripts" "$SB/services/ytdlp" "$SB/bin" "$SB/calls"
  cp "$REPO/scripts/lib.sh" "$SB/scripts/"
  cp "$REPO/services/ytdlp/ytdlp.sh" "$SB/services/ytdlp/"
  chmod +x "$SB/services/ytdlp/ytdlp.sh"
  # docker stub: call N is saved as calls/N (argv, one per line).
  #   FAKE_IMAGE_MISSING=1  `image inspect` fails (forces the auto-build)
  #   FAKE_RUN_RC=N         `run` exits N
  cat > "$SB/bin/docker" <<'SH'
#!/usr/bin/env bash
dir="${FAKE_CALLS:?}"
n=$(( $(find "$dir" -type f | wc -l) + 1 ))
printf '%s\n' "$@" > "$dir/$n"
case "${1:-} ${2:-}" in
  "image inspect") [ -z "${FAKE_IMAGE_MISSING:-}" ] || exit 1; exit 0 ;;
  "build "*) exit 0 ;;
  "run "*) echo "yt-dlp output"; exit "${FAKE_RUN_RC:-0}" ;;
  *) echo "docker stub: unsupported: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$SB/bin/docker"
}

# yt <args...>: run the wrapper from $CWD (default: the sandbox) with a clean
# environment for the settings under test. Sets OUT (stdout+stderr) and RC.
# Extra environment for one call goes in YT_ENV (an array of NAME=value).
YT_ENV=()
yt() {
  set +e
  OUT="$(cd "${CWD:-$SB}" && env -u YTDLP_VERSION -u YTDLP_DENO_VERSION -u YTDLP_DOWNLOAD_DIR \
      -u TZ -u YTDLP_SUBLANGS -u YTDLP_COOKIES \
      PATH="$SB/bin:$PATH" FAKE_CALLS="$SB/calls" "${YT_ENV[@]+"${YT_ENV[@]}"}" \
      "$SB/services/ytdlp/ytdlp.sh" "$@" 2>&1)"
  RC=$?
  set -e
  YT_ENV=()
}

ncalls() { find "$SB/calls" -type f | wc -l | tr -d ' '; }
# File holding the argv of the LAST docker call whose first arg is $1 and, if
# $2 is not empty, whose second arg is $2.
call_of() {
  local f found=""
  for f in $(ls "$SB/calls" | sort -n); do
    [ "$(sed -n 1p "$SB/calls/$f")" = "$1" ] || continue
    [ -z "$2" ] || [ "$(sed -n 2p "$SB/calls/$f")" = "$2" ] || continue
    found="$SB/calls/$f"
  done
  [ -n "$found" ] && printf '%s\n' "$found"
}
RUN() { call_of run --rm; }
# has_seq FILE a b c: lines a, b, c appear consecutively in FILE.
has_seq() {
  local file="$1"; shift
  awk -v want="$(printf '%s\x1f' "$@")" '
    BEGIN { n = split(want, w, "\x1f") - 1 }
    { l[NR] = $0 }
    END {
      for (i = 1; i + n - 1 <= NR; i++) {
        ok = 1
        for (j = 1; j <= n; j++) if (l[i + j - 1] != w[j]) { ok = 0; break }
        if (ok) exit 0
      }
      exit 1
    }' "$file"
}
has_line() { grep -qxF -- "$2" "$1"; }
out_has() { grep -qF -- "$1" <<< "$OUT"; }
# Everything after the first "--" in FILE, one per line.
after_dd() { sed -n '/^--$/,$p' "$1" | sed 1d; }
# The host side of the -v that targets /downloads in the run call.
dl_mount() { sed -n '/^-v$/{n;p;}' "$(RUN)" | sed -n 's|:/downloads$||p'; }

URL="https://example.com/watch?v=1"
URL2="http://example.org/a b"

# --- 1. help -------------------------------------------------------------------
new_sandbox
yt help
check "help exits 0" test "$RC" -eq 0
check "help lists the subcommands" out_has "./ytdlp.sh playlist <url>"
check "help documents the settings order" out_has "the repo's .env"
check "help prints no code (no 'set -euo')" not out_has "set -euo pipefail"
check "help prints no code (no SCRIPT_DIR=)" not out_has 'SCRIPT_DIR='
check "help prints no comment rule" not out_has "====="
check "help calls no docker" test "$(ncalls)" -eq 0
yt
check "no subcommand = help, exit 0" test "$RC" -eq 0
check "no subcommand prints the usage" out_has "Usage:"
for h in -h --help; do
  yt "$h"
  check "$h prints the usage, exit 0" test "$RC" -eq 0 -a -n "$(grep -F 'Usage:' <<< "$OUT")"
done

# --- 2. guardrails: refusals --------------------------------------------------
new_sandbox
yt bogus "$URL"
check "unknown subcommand exits 2" test "$RC" -eq 2
for bad in "file:///etc/passwd" "--exec=touch /tmp/x" "-o" "ftp://x" "HTTPS://upper" "javascript:alert(1)" ""; do
  yt video "$URL" "$bad"
  check "refuses URL '${bad}' (exit 2)" test "$RC" -eq 2
done
check "a refused URL never reaches docker" test "$(ncalls)" -eq 0
yt video
check "video without URL exits 2" test "$RC" -eq 2
yt meta "$URL" "$URL"
check "meta takes exactly one URL" test "$RC" -eq 2
yt formats
check "formats without URL exits 2" test "$RC" -eq 2
check "no docker call for any usage error" test "$(ncalls)" -eq 0
YT_ENV=(YTDLP_COOKIES="$SB/missing-cookies.txt"); yt audio "$URL"
check "missing cookies file exits 2" test "$RC" -eq 2
check "missing cookies file is named" out_has "missing-cookies.txt"
check "missing cookies: yt-dlp never runs" not RUN

# --- 3. guardrails: what reaches yt-dlp ---------------------------------------
for sub in video audio subs thumb playlist; do
  new_sandbox
  yt "$sub" "$URL" "$URL2"
  check "$sub: exit 0" test "$RC" -eq 0
  check "$sub: --ignore-config right after the image" has_seq "$(RUN)" "donalabs/ytdlp:2026.7.4" "--ignore-config"
  check "$sub: URLs come last, after --, untouched" \
    test "$(after_dd "$(RUN)")" = "$(printf '%s\n%s' "$URL" "$URL2")"
  check "$sub: a single --" test "$(grep -cx -- '--' "$(RUN)")" -eq 1
  check "$sub: no --exec" not has_line "$(RUN)" "--exec"
done
for sub in meta formats; do
  new_sandbox
  yt "$sub" "$URL"
  check "$sub: --ignore-config right after the image" has_seq "$(RUN)" "donalabs/ytdlp:2026.7.4" "--ignore-config"
  check "$sub: the URL is the only arg after --" test "$(after_dd "$(RUN)")" = "$URL"
done
new_sandbox
yt playlist "$URL"
check "playlist: --yes-playlist" has_line "$(RUN)" "--yes-playlist"
new_sandbox
yt video "$URL"
check "video: --no-playlist" has_line "$(RUN)" "--no-playlist"
check "video: throwaway container (--rm)" has_seq "$(RUN)" run --rm
yt download "$URL"
check "download is an alias of video" has_line "$(RUN)" "--no-playlist"
yt version
check "version: runs --ignore-config --version" has_seq "$(RUN)" "--ignore-config" "--version"

new_sandbox
printf 'cookie' > "$SB/cookies.txt"
YT_ENV=(YTDLP_COOKIES="cookies.txt"); yt audio "$URL"
check "cookies: exit 0" test "$RC" -eq 0
check "cookies: mounted read-only by absolute path" has_seq "$(RUN)" -v "$SB/cookies.txt:/config/cookies.txt:ro"
check "cookies: --cookies points at the mount, before --" \
  test "$(sed -n '/^--$/q;p' "$(RUN)" | grep -A1 -x -- '--cookies' | tail -1)" = "/config/cookies.txt"
new_sandbox
yt audio "$URL"
check "no cookies: no --cookies flag" not has_line "$(RUN)" "--cookies"
YT_ENV=(YTDLP_SUBLANGS="es.*"); yt subs "$URL"
check "subs: YTDLP_SUBLANGS from the shell" has_seq "$(RUN)" --sub-langs "es.*"

new_sandbox
YT_ENV=(FAKE_RUN_RC=7); yt video "$URL"
check "yt-dlp's exit status is propagated" test "$RC" -eq 7

# --- 4. settings: defaults, .env, shell -----------------------------------------
new_sandbox
yt video "$URL"
check "no .env: default image tag" has_line "$(RUN)" "donalabs/ytdlp:2026.7.4"
check "no .env: TZ=UTC" has_seq "$(RUN)" -e "TZ=UTC"
check "no .env: downloads next to the script" test "$(dl_mount)" = "$SB/services/ytdlp/downloads"
check "no .env: the download dir is created" test -d "$SB/services/ytdlp/downloads"

new_sandbox
printf 'YTDLP_VERSION=2027.1.15\r\nYTDLP_DENO_VERSION="3.0.0" # pinned\r\nTZ=Europe/Madrid\r\nYTDLP_DOWNLOAD_DIR=./media/yt\r\n' > "$SB/.env"
# Run from another directory, so "relative to the repo root" and "relative to
# the current directory" give different answers.
CWD="$SB/services/ytdlp" yt video "$URL"
check ".env: image tag from YTDLP_VERSION (CRLF file)" has_line "$(RUN)" "donalabs/ytdlp:2027.1.15"
check ".env: inspects that image" has_line "$(call_of image inspect)" "donalabs/ytdlp:2027.1.15"
check ".env: TZ from .env" has_seq "$(RUN)" -e "TZ=Europe/Madrid"
check ".env: relative download dir is read from the repo root" test "$(dl_mount)" = "$SB/media/yt"
check ".env: ... and created there" test -d "$SB/media/yt"
yt build
check ".env: build tags the .env version" has_seq "$(call_of build "")" -t "donalabs/ytdlp:2027.1.15"
check ".env: build passes YTDLP_VERSION" has_seq "$(call_of build "")" --build-arg "YTDLP_VERSION=2027.1.15"
check ".env: build passes the quoted Deno version" has_seq "$(call_of build "")" --build-arg "DENO_VERSION=3.0.0"
check ".env: build context is the service dir" test "$(tail -1 "$(call_of build "")")" = "$SB/services/ytdlp"

new_sandbox
printf 'YTDLP_VERSION=2027.1.15\nYTDLP_DOWNLOAD_DIR=./media/yt\nTZ=Europe/Madrid\n' > "$SB/.env"
mkdir -p "$SB/elsewhere"
YT_ENV=(YTDLP_VERSION=2028.2.2 YTDLP_DOWNLOAD_DIR=dl TZ=Asia/Tokyo); CWD="$SB/elsewhere" yt video "$URL"
check "shell beats .env: image tag" has_line "$(RUN)" "donalabs/ytdlp:2028.2.2"
check "shell beats .env: TZ" has_seq "$(RUN)" -e "TZ=Asia/Tokyo"
check "shell relative dir: from the current directory, absolute" test "$(dl_mount)" = "$SB/elsewhere/dl"
check "shell relative dir is never a named volume" not has_line "$(RUN)" "dl:/downloads"

# An exported CDPATH must not redirect the relative dirs (download dir, cookies).
new_sandbox
mkdir -p "$SB/cdpath/dl" "$SB/cdpath/ck" "$SB/elsewhere/ck"
printf 'cookie' > "$SB/elsewhere/ck/cookies.txt"
YT_ENV=(CDPATH="$SB/cdpath" YTDLP_DOWNLOAD_DIR=dl YTDLP_COOKIES=ck/cookies.txt); CWD="$SB/elsewhere" yt audio "$URL"
check "CDPATH: exit 0" test "$RC" -eq 0
check "CDPATH: download dir is still the one under the current directory" test "$(dl_mount)" = "$SB/elsewhere/dl"
check "CDPATH: cookies are still the ones under the current directory" \
  has_seq "$(RUN)" -v "$SB/elsewhere/ck/cookies.txt:/config/cookies.txt:ro"

new_sandbox
printf 'YTDLP_VERSION=\nYTDLP_DOWNLOAD_DIR=\n' > "$SB/.env"
yt video "$URL"
check "empty .env values fall back to the defaults (tag)" has_line "$(RUN)" "donalabs/ytdlp:2026.7.4"
check "empty .env values fall back to the defaults (dir)" test "$(dl_mount)" = "$SB/services/ytdlp/downloads"

new_sandbox
printf 'YTDLP_DOWNLOAD_DIR=%s/abs dir\n' "$SB" > "$SB/.env"
yt video "$URL"
check ".env absolute dir (with a space) used as is" test "$(dl_mount)" = "$SB/abs dir"

new_sandbox
printf 'YTDLP_DOWNLOAD_DIR=~/yt-media\n' > "$SB/.env"
YT_ENV=(HOME="$SB/home"); yt video "$URL"
check ".env ~/ dir is under \$HOME" test "$(dl_mount)" = "$SB/home/yt-media"

# The shipped .env.example: with it, the wrapper and Compose agree on the dir.
new_sandbox
cp "$REPO/.env.example" "$SB/.env"
yt video "$URL"
check ".env.example: default image tag" has_line "$(RUN)" "donalabs/ytdlp:2026.7.4"
check ".env.example: downloads in services/ytdlp/downloads" test "$(dl_mount)" = "$SB/services/ytdlp/downloads"
check ".env.example: YTDLP_DOWNLOAD_DIR is empty (Compose default ./downloads)" \
  grep -qx 'YTDLP_DOWNLOAD_DIR=' "$REPO/.env.example"

# .env values are data, never shell code.
new_sandbox
printf 'YTDLP_VERSION=$(touch %s/pwned)\nTZ=`touch %s/pwned2`\n' "$SB" "$SB" > "$SB/.env"
yt version
check ".env values are not shell-evaluated" not test -e "$SB/pwned"
check ".env values are not shell-evaluated (backticks)" not test -e "$SB/pwned2"

# --- 5. auto-build -------------------------------------------------------------
new_sandbox
printf 'YTDLP_VERSION=2027.1.15\n' > "$SB/.env"
YT_ENV=(FAKE_IMAGE_MISSING=1); yt meta "$URL"
check "missing image: builds it, then runs" test -n "$(call_of build "")"
check "missing image: build uses the .env version" has_seq "$(call_of build "")" -t "donalabs/ytdlp:2027.1.15"
check "missing image: meta stdout is only yt-dlp's (build log on stderr)" \
  test "$(cd "$SB" && env -u YTDLP_VERSION FAKE_IMAGE_MISSING=1 PATH="$SB/bin:$PATH" FAKE_CALLS="$SB/calls" \
          "$SB/services/ytdlp/ytdlp.sh" meta "$URL" 2>/dev/null)" = "yt-dlp output"

echo
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
