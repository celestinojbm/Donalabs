#!/bin/sh
# =============================================================================
# Build-time guard for the yt-dlp image: the Dockerfile runs it before installing
# anything, so `docker compose --profile tools build ytdlp` and a plain
# `docker build` refuse a vulnerable YTDLP_VERSION too, not only ./ytdlp.sh.
#
#   sh check-version.sh VERSION     exit 0 if VERSION is allowed, 2 if not
#
# Same rule as require_safe_version in ytdlp.sh: VERSION must be a plain release
# number (2 to 4 dot-separated groups of 1 to 9 digits; leading zeros allowed,
# 2026.07.04 == 2026.7.4 as pip reads it) and >= MIN_YTDLP_VERSION. Anything
# else is refused because it cannot be compared: "latest", a pre-release such as
# 2026.7.4.dev0 or 2026.7.4rc1 (pip orders those BEFORE 2026.7.4), garbage.
#
# POSIX sh on purpose: the image's /bin/sh is dash. Keep MIN_YTDLP_VERSION equal
# to the one in ytdlp.sh (tests/ytdlp.test.sh fails if they differ); raise both,
# never lower them, when a newer release fixes another advisory.
# =============================================================================
set -eu

# 2026.07.04 fixes CVE-2026-55404.
MIN_YTDLP_VERSION="2026.7.4"

die() { echo "check-version: $*" >&2; exit 2; }

# norm VERSION: prints its 4 parts (missing parts are 0), or fails if VERSION is
# not a plain release number. They are compared with test's -gt/-lt, which read
# decimal, so 08 is 8 (never octal) and 07 equals 7.
norm() {
  case "$1" in ''|.*|*.|*..*|*[!0-9.]*) return 1 ;; esac
  rest="$1." out="" n=0
  while [ -n "$rest" ]; do
    p="${rest%%.*}"; rest="${rest#*.}"
    [ "${#p}" -le 9 ] || return 1
    out="$out $p"; n=$((n + 1))
  done
  [ "$n" -ge 2 ] && [ "$n" -le 4 ] || return 1
  while [ "$n" -lt 4 ]; do out="$out 0"; n=$((n + 1)); done
  echo "$out"
}

[ "$#" -eq 1 ] || die "usage: check-version.sh VERSION"
version="$1"

have="$(norm "$version")" \
  || die "YTDLP_VERSION '${version}' is not a plain release number (like ${MIN_YTDLP_VERSION}); refusing, it cannot be checked against the minimum ${MIN_YTDLP_VERSION}"
want="$(norm "$MIN_YTDLP_VERSION")"

# $1..$4 = the requested version, $5..$8 = the minimum, compared part by part.
# shellcheck disable=SC2086 # word splitting of the two lists is intended
set -- $have $want
for _ in 1 2 3 4; do
  [ "$1" -gt "$5" ] && exit 0
  [ "$1" -lt "$5" ] && die "YTDLP_VERSION ${version} is older than ${MIN_YTDLP_VERSION} (fixes CVE-2026-55404); refusing to build it. Set YTDLP_VERSION=${MIN_YTDLP_VERSION} or newer in .env"
  shift
done
exit 0
