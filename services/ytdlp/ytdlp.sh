#!/usr/bin/env bash
# =============================================================================
# DonaLabs — safe yt-dlp wrapper
#
# A thin, SAFE front-end over the containerized yt-dlp. It exposes a fixed set of
# subcommands with curated flags. It deliberately does NOT:
#   * pass arbitrary flags through to yt-dlp (which could enable --exec = RCE),
#   * read user yt-dlp config files (runs with --ignore-config),
#   * build shell strings from user input (URLs are passed as argv after `--`).
#
# Usage:
#   ./ytdlp.sh video <url> [url...]      Download best video+audio (mp4)
#   ./ytdlp.sh audio <url> [url...]      Extract audio to mp3
#   ./ytdlp.sh subs  <url> [url...]      Download subtitles only (srt)
#   ./ytdlp.sh thumb <url> [url...]      Download thumbnail only
#   ./ytdlp.sh meta  <url>               Print metadata as JSON (stdout)
#   ./ytdlp.sh formats <url>             List available formats (read-only)
#   ./ytdlp.sh playlist <url>            Download a whole playlist (mp4)
#   ./ytdlp.sh version                   Print the yt-dlp version
#   ./ytdlp.sh build                     (Re)build the image
#
# Settings (shell environment first, then the repo's .env, then the default,
# the same order Docker Compose uses):
#   YTDLP_VERSION       Image/package version (default 2026.7.4). Versions
#                       older than 2026.7.4 (CVE-2026-55404) are refused.
#   YTDLP_DENO_VERSION  Deno version baked into the image (default 2.9.1)
#   YTDLP_DOWNLOAD_DIR  Output directory (default: ./downloads next to this
#                       script). Relative: to the repo root if it comes from
#                       .env, to the current directory if from the shell.
#   TZ                  Timezone inside the container (default UTC)
# Shell environment only:
#   YTDLP_SUBLANGS      Subtitle languages for `subs` (default: en.*)
#   YTDLP_COOKIES       Path to a cookies.txt (optional; mounted read-only)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "${SCRIPT_DIR}/../../scripts/lib.sh"

die() { echo "ytdlp: $*" >&2; exit 2; }

# setting VAR DEFAULT: $VAR if set and non-empty, else its value in .env (parsed
# like Compose, never shell-evaluated), else DEFAULT. Without this, bumping
# YTDLP_VERSION in .env (the documented way to pick up a security fix) changed
# what `docker compose build` produced but not what this wrapper built and ran.
FROM_ENV_FILE=0
setting() {
  local val="${!1:-}"
  FROM_ENV_FILE=0
  if [ -z "$val" ] && [ -f "$ENV_FILE" ]; then
    val="$(env_get "$ENV_FILE" "$1")" || val=""
    [ -z "$val" ] || FROM_ENV_FILE=1
  fi
  SETTING="${val:-$2}"
}

setting YTDLP_VERSION 2026.7.4;      YTDLP_VERSION="$SETTING"
setting YTDLP_DENO_VERSION 2.9.1;    DENO_VERSION="$SETTING"
setting TZ UTC;                      CONTAINER_TZ="$SETTING"
setting YTDLP_DOWNLOAD_DIR "${SCRIPT_DIR}/downloads"; DOWNLOAD_DIR="$SETTING"
if [ "$FROM_ENV_FILE" -eq 1 ]; then
  case "$DOWNLOAD_DIR" in
    /*) ;;
    \~|\~/*) DOWNLOAD_DIR="${HOME}${DOWNLOAD_DIR#\~}" ;;
    *) DOWNLOAD_DIR="${DONALABS_ROOT}/${DOWNLOAD_DIR#./}" ;;
  esac
fi
IMAGE="donalabs/ytdlp:${YTDLP_VERSION}"
SUBLANGS="${YTDLP_SUBLANGS:-en.*}"

# Oldest yt-dlp this wrapper will build or run: 2026.07.04 fixes CVE-2026-55404.
# Raise it (never lower it) when a newer release fixes another advisory, here
# and in check-version.sh (the image build's copy of this rule; tests compare them).
MIN_YTDLP_VERSION="2026.7.4"

# version_ge VER MIN: true if VER >= MIN, both plain release numbers (2 to 4
# dot-separated integers, leading zeros allowed: 2026.07.04 == 2026.7.4, as pip
# reads them). Missing parts count as 0.
version_ge() {
  local -a a b
  local i x y
  IFS=. read -ra a <<< "$1"
  IFS=. read -ra b <<< "$2"
  for i in 0 1 2 3; do
    x=$((10#${a[i]:-0})); y=$((10#${b[i]:-0}))
    [ "$x" -eq "$y" ] || { [ "$x" -gt "$y" ]; return; }
  done
  return 0
}

# Refuses, before any docker call, a YTDLP_VERSION older than MIN_YTDLP_VERSION
# (e.g. an old .env pinning a vulnerable release) or one that is not a plain
# release number and so cannot be compared ("latest", a pre-release like
# 2026.7.4.dev0 or rc1, which pip orders BEFORE 2026.7.4, or garbage).
require_safe_version() {
  [[ "$YTDLP_VERSION" =~ ^[0-9]{1,9}(\.[0-9]{1,9}){1,3}$ ]] \
    || die "YTDLP_VERSION '${YTDLP_VERSION}' is not a plain release number (like ${MIN_YTDLP_VERSION}); refusing, it cannot be checked against the minimum ${MIN_YTDLP_VERSION}"
  version_ge "$YTDLP_VERSION" "$MIN_YTDLP_VERSION" \
    || die "YTDLP_VERSION ${YTDLP_VERSION} is older than ${MIN_YTDLP_VERSION} (fixes CVE-2026-55404); refusing to build or run it. Set YTDLP_VERSION=${MIN_YTDLP_VERSION} or newer in .env"
}

# Only accept http(s) URLs. This also prevents a value beginning with '-' from
# being interpreted as a yt-dlp option.
validate_url() {
  case "$1" in
    https://*|http://*) : ;;
    *) die "refusing non-http(s) URL: '$1'";;
  esac
}

ensure_image() {
  require_safe_version
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "ytdlp: image $IMAGE not found — building..." >&2
    docker build --build-arg "YTDLP_VERSION=${YTDLP_VERSION}" --build-arg "DENO_VERSION=${DENO_VERSION}" -t "$IMAGE" "$SCRIPT_DIR" >&2
  fi
}

# run <yt-dlp args...> — executes yt-dlp in a throwaway container.
run() {
  mkdir -p "$DOWNLOAD_DIR"
  # Absolute, always: `-v downloads:/downloads` would silently write into a
  # Docker named volume called "downloads" instead of the host directory.
  # CDPATH is cleared: an exported one makes `cd dl` jump to $CDPATH/dl and
  # print it, which would mount the wrong directory (or a two-line path).
  local dir; dir="$(CDPATH='' cd -- "$DOWNLOAD_DIR" && pwd)"
  local -a mounts=(-v "${dir}:/downloads")
  if [ -n "${YTDLP_COOKIES:-}" ]; then
    [ -f "$YTDLP_COOKIES" ] || die "YTDLP_COOKIES file not found: $YTDLP_COOKIES"
    mounts+=(-v "$(CDPATH='' cd -- "$(dirname "$YTDLP_COOKIES")" && pwd)/$(basename "$YTDLP_COOKIES"):/config/cookies.txt:ro")
  fi
  docker run --rm -i "${mounts[@]}" -e "TZ=${CONTAINER_TZ}" "$IMAGE" --ignore-config "$@"
}

# Assemble the cookies flag (if any) once.
cookies_flag() { [ -n "${YTDLP_COOKIES:-}" ] && printf -- '--cookies\n/config/cookies.txt\n'; }

cmd="${1:-}"; shift || true

case "$cmd" in
  video|download)
    [ "$#" -ge 1 ] || die "usage: ytdlp.sh video <url> [url...]"
    for u in "$@"; do validate_url "$u"; done
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run -f "bv*+ba/b" --merge-output-format mp4 --no-playlist \
        -o "%(title)s [%(id)s].%(ext)s" "${ck[@]}" -- "$@"
    ;;
  audio)
    [ "$#" -ge 1 ] || die "usage: ytdlp.sh audio <url> [url...]"
    for u in "$@"; do validate_url "$u"; done
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run -x --audio-format mp3 --audio-quality 0 --no-playlist \
        -o "%(title)s [%(id)s].%(ext)s" "${ck[@]}" -- "$@"
    ;;
  subs)
    [ "$#" -ge 1 ] || die "usage: ytdlp.sh subs <url> [url...]"
    for u in "$@"; do validate_url "$u"; done
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run --skip-download --write-subs --write-auto-subs \
        --sub-langs "$SUBLANGS" --convert-subs srt --no-playlist \
        -o "%(title)s [%(id)s].%(ext)s" "${ck[@]}" -- "$@"
    ;;
  thumb)
    [ "$#" -ge 1 ] || die "usage: ytdlp.sh thumb <url> [url...]"
    for u in "$@"; do validate_url "$u"; done
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run --skip-download --write-thumbnail --no-playlist \
        -o "%(title)s [%(id)s].%(ext)s" "${ck[@]}" -- "$@"
    ;;
  meta)
    [ "$#" -eq 1 ] || die "usage: ytdlp.sh meta <url>"
    validate_url "$1"
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run -J --no-playlist "${ck[@]}" -- "$1"
    ;;
  formats)
    [ "$#" -eq 1 ] || die "usage: ytdlp.sh formats <url>"
    validate_url "$1"
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run -F --no-playlist "${ck[@]}" -- "$1"
    ;;
  playlist)
    [ "$#" -ge 1 ] || die "usage: ytdlp.sh playlist <url> [url...]"
    for u in "$@"; do validate_url "$u"; done
    ensure_image
    mapfile -t ck < <(cookies_flag)
    run -f "bv*+ba/b" --merge-output-format mp4 --yes-playlist \
        -o "%(playlist_title)s/%(playlist_index)03d - %(title)s [%(id)s].%(ext)s" \
        "${ck[@]}" -- "$@"
    ;;
  version)
    ensure_image
    run --version
    ;;
  build)
    require_safe_version
    docker build --build-arg "YTDLP_VERSION=${YTDLP_VERSION}" --build-arg "DENO_VERSION=${DENO_VERSION}" -t "$IMAGE" "$SCRIPT_DIR"
    ;;
  ""|help|-h|--help)
    # The header comment only: from the line after the opening rule up to the
    # closing one (the old fixed range, 2,40p, also printed 12 lines of code).
    sed -n '3,/^# =====/{/^# =====/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
    ;;
  *)
    die "unknown subcommand '$cmd' (try: ytdlp.sh help)"
    ;;
esac
