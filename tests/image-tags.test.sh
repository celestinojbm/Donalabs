#!/usr/bin/env bash
# Image versions, as docs/security.md ("Pin versions") promises:
#   * every *_IMAGE_TAG in .env.example is an exact version (x.y.z), never a tag
#     upstream moves (latest, 2-alpine);
#   * the defaults in the compose files (used when .env lacks the key) resolve to
#     the same images as .env.example, so the two cannot drift apart;
#   * no image, databases included, is untagged or on a tag without a version;
#   * scripts/proxy.sh's own Caddy default is the compose one.
#
# Images are read with the real `docker compose config` (no daemon, nothing is
# pulled): required in CI, skipped elsewhere if missing.
#
#   bash tests/image-tags.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "image tags"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- .env.example ------------------------------------------------------------
exact() { [[ "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9_.-]+)?$ ]]; }
keys=()
while IFS='=' read -r key val; do
  keys+=("$key")
  check ".env.example: $key=$val is an exact version" exact "$val"
done < <(grep -E '^[A-Z0-9_]+_IMAGE_TAG=' "$REPO/.env.example")
check ".env.example: found the *_IMAGE_TAG settings" [ "${#keys[@]}" -ge 7 ]

# --- compose -----------------------------------------------------------------
if ! docker compose version >/dev/null 2>&1; then
  if [ "${CI:-}" = "true" ]; then
    fail "docker compose is required in CI"
  else
    echo "  skip  compose images: docker compose not found"
  fi
  echo "  $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]; exit
fi

# A value exported in the caller's shell would win over the env file.
unset_args=(-u YTDLP_VERSION)
for key in "${keys[@]}"; do unset_args+=(-u "$key"); done

# images ENV_FILE: every image of the stack and the proxy, one per line.
images() {
  local f
  for f in docker-compose.yml proxy/docker-compose.yml; do
    env "${unset_args[@]}" docker compose -f "$REPO/$f" --env-file "$1" --profile tools config --images || return 1
  done | sort -u
}

# has_version IMAGE: its tag starts with a version number.
has_version() { [[ "${1##*/}" =~ :v?[0-9]+([.@-]|$) ]]; }

# Without the image tags, everything else as shipped: the compose defaults.
grep -vE '^([A-Z0-9_]+_IMAGE_TAG|YTDLP_VERSION)=' "$REPO/.env.example" > "$WORK/defaults.env"

if images "$REPO/.env.example" > "$WORK/example" 2> "$WORK/err" \
   && images "$WORK/defaults.env" > "$WORK/defaults" 2> "$WORK/err"; then
  if drift="$(diff "$WORK/example" "$WORK/defaults")"; then
    pass "compose defaults match .env.example"
  else
    fail "compose defaults differ from .env.example (< .env.example, > default):" "$drift"
  fi
  while IFS= read -r image; do
    check "$image has a version" has_version "$image"
  done < "$WORK/example"
  caddy="$(grep '^caddy:' "$WORK/defaults" || true)"
  check "the proxy's image is listed" [ -n "$caddy" ]
  check "proxy.sh uses the same default Caddy as compose" \
    grep -qxF "CADDY_DEFAULT_TAG=\"${caddy#caddy:}\"" "$REPO/scripts/proxy.sh"
else
  fail "docker compose config --images failed" "$(head -c 400 "$WORK/err")"
fi

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
