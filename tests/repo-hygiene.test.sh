#!/usr/bin/env bash
# Tracked files must never include private keys or real .env files:
#   * no tracked file contains a PEM private key block ("BEGIN ... PRIVATE KEY");
#   * no tracked file is named like key material (*.key, *.p12, *.pfx, id_rsa,
#     id_ed25519, ...) or like a real environment file (.env, *.env, but not
#     .env.example);
#   * the checker itself catches a planted key and a planted .env (in a
#     throwaway repository), so a broken pattern cannot pass silently.
#
# Background: running Caddy on the host with its data dir at the repo root
# (caddy/pki/authorities/local/*.key) once got its local CA's private keys
# committed. .gitignore now ignores /caddy/; this test catches the rest.
#
#   bash tests/repo-hygiene.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "repo hygiene"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }

if ! command -v git >/dev/null 2>&1 || ! git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
  if [ "${CI:-}" = "true" ]; then
    fail "git and a git checkout are required in CI"
    echo "  $PASS passed, $FAIL failed"; exit 1
  fi
  echo "  skip  not a git checkout"
  exit 0
fi

# PEM private key header, written so this file does not match it itself.
PEM_RE='-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----'
# Names of key material and of real environment files.
NAME_RE='(^|/)(id_(rsa|dsa|ecdsa|ed25519)|[^/]*\.(key|p12|pfx|jks|keystore))$|(^|/)(\.env|[^/]*\.env)$'

# leaks DIR: print every tracked file of the repository at DIR that holds a
# private key or is named like key material or a real .env. Empty = clean.
leaks() {
  local dir="$1"
  {
    git -C "$dir" grep -lIE -e "$PEM_RE" -- . 2>/dev/null || true
    git -C "$dir" ls-files | grep -E "$NAME_RE" || true
  } | sort -u
}

# --- the checker catches what it should ---------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
plant() { # NAME CONTENT: commit one file into a fresh throwaway repo, run leaks
  local r="$WORK/r.$RANDOM$RANDOM"
  git init -q "$r"
  mkdir -p "$r/$(dirname "$1")"
  printf '%s\n' "$2" > "$r/$1"
  printf 'x\n' > "$r/README"
  git -C "$r" add -A
  leaks "$r"
}
pem="$(printf -- '-----BEGIN EC %s-----\nAAAA\n-----END EC %s-----' 'PRIVATE KEY' 'PRIVATE KEY')"
pem8="$(printf -- '-----BEGIN %s-----\nAAAA' 'PRIVATE KEY')"
[ "$(plant caddy/pki/authorities/local/root.key "$pem")" = "caddy/pki/authorities/local/root.key" ] \
  && pass "catches a committed Caddy CA key (*.key with a PEM block)" || fail "missed a committed *.key"
[ "$(plant certs/server.pem "$pem8")" = "certs/server.pem" ] \
  && pass "catches a PEM private key in any file name" || fail "missed a PEM private key in server.pem"
[ "$(plant notes.txt "$pem")" = "notes.txt" ] \
  && pass "catches a private key pasted into a text file" || fail "missed a key in notes.txt"
[ "$(plant .env "SECRET=1")" = ".env" ] && pass "catches a committed .env" || fail "missed .env"
[ "$(plant services/x/prod.env "SECRET=1")" = "services/x/prod.env" ] && pass "catches a committed *.env" || fail "missed prod.env"
[ "$(plant .ssh/id_ed25519 "x")" = ".ssh/id_ed25519" ] && pass "catches an SSH key by name" || fail "missed id_ed25519"
[ -z "$(plant .env.example "SECRET=GENERATE")" ] && pass ".env.example is allowed" || fail ".env.example flagged"
[ -z "$(plant certs/root.crt "-----BEGIN CERTIFICATE-----")" ] && pass "a public certificate is allowed" || fail "root.crt flagged"

# --- this repository ----------------------------------------------------------
found="$(leaks "$REPO")"
if [ -z "$found" ]; then
  pass "no private key or real .env is tracked"
else
  fail "tracked files that look like secrets (remove them, rotate if real):" "$(tr '\n' ' ' <<<"$found")"
fi
if git -C "$REPO" check-ignore -q --no-index caddy/pki/authorities/local/root.key; then
  pass "Caddy's data dir at the repo root is git-ignored"
else
  fail "caddy/ at the repo root is not git-ignored"
fi

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
