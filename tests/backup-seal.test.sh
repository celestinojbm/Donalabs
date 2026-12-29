#!/usr/bin/env bash
# Tests for scripts/backup-seal.sh (encrypt a backup into one file to keep a
# copy off-host, and open it again):
#
#   1. keygen: a 0600 random passphrase file, never overwritten;
#   2. seal: encrypted (no plaintext inside), 0600, refuses incomplete backups,
#      existing outputs, symlinks, hard links, an output inside the backup
#      (also through '..' or a symlink); the read-back writes no plaintext next
#      to the output and fails on a gpg failure; --latest skips incomplete
#      backups; nothing left behind on failure;
#   3. the passphrase file: missing, empty, CRLF, readable by others, taken
#      from the environment or from .env;
#   4. verify / unseal: byte-identical round trip (hidden files, empty folders,
#      folder mtime kept), wrong passphrase, tampered and truncated files, never
#      overwriting, nothing written on failure;
#   5. hostile sealed files (link, '..', absolute path, two top-level folders,
#      no MANIFEST.txt) are refused and nothing escapes the destination;
#      setuid/setgid bits are cleared;
#   6. a sealed file opens with plain `gpg`, without this repository;
#   7. no temporary gpg home or gpg-agent is left behind;
#   8. usage errors exit 2;
#   9. the whole path: backup.sh -> seal -> original deleted -> unseal ->
#      restore.sh brings the data back (tests/fakes/docker, no daemon).
#
# Needs gpg (GnuPG 2.2.7+, for --no-symkey-cache), as the script does.
# CI=true makes a missing gpg a failure, not a skip.
#
#   bash tests/backup-seal.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

echo "backup-seal.sh"

PASS=0 FAIL=0
pass() { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "command: $*"; fi; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }

if ! command -v gpg >/dev/null 2>&1; then
  if [ "${CI:-}" = "true" ]; then
    fail "gpg is required in CI"
    echo "  $PASS passed, $FAIL failed"; exit 1
  fi
  echo "  skip  gpg not installed"
  exit 0
fi

ALL_PG="donalabs-calcom-db donalabs-plausible-db donalabs-penpot-db donalabs-n8n-db"
ALL_APPS="donalabs-vaultwarden donalabs-open-webui donalabs-n8n donalabs-plausible donalabs-plausible-clickhouse donalabs-penpot-backend donalabs-penpot-frontend"
ALL_VOLS="donalabs_vaultwarden_data donalabs_open_webui_data donalabs_n8n_data donalabs_penpot_assets donalabs_plausible_data donalabs_plausible_event_data"
VOLUME_USERS="donalabs_vaultwarden_data=donalabs-vaultwarden donalabs_open_webui_data=donalabs-open-webui donalabs_n8n_data=donalabs-n8n donalabs_penpot_assets=donalabs-penpot-frontend,donalabs-penpot-backend donalabs_plausible_data=donalabs-plausible donalabs_plausible_event_data=donalabs-plausible-clickhouse"

ORIG_TMP="${TMPDIR:-/tmp}"
SANDBOXES=()
cleanup() { [ "${#SANDBOXES[@]}" -eq 0 ] || rm -rf "${SANDBOXES[@]}"; }
trap cleanup EXIT

# new_sandbox: a copy of the scripts, a private TMPDIR (to spot leftovers) and
# a fixture backup backups/20261201-030000 (COMPLETE, with a hidden file and an
# empty folder). The passphrase file is created by keygen.
new_sandbox() {
  SB="$(mktemp -d "${ORIG_TMP%/}/seal-test.XXXXXX")"
  SANDBOXES+=("$SB")
  mkdir -p "$SB/scripts" "$SB/backups" "$SB/tmp" "$SB/bin"
  cp "$REPO/backup.sh" "$SB/"
  cp "$REPO/scripts/lib.sh" "$REPO/scripts/restore.sh" "$REPO/scripts/backup-seal.sh" "$SB/scripts/"
  cp "$HERE/fakes/docker" "$SB/bin/docker"
  chmod +x "$SB/backup.sh" "$SB/scripts/"*.sh "$SB/bin/docker"
  export TMPDIR="$SB/tmp"
  unset BACKUP_PASSPHRASE_FILE
  BK="$SB/backups/20261201-030000"
  mkdir -p "$BK/sub/empty"
  printf 'dump\n' > "$BK/calcom_pg.sql.gz"
  printf 'N8N_ENCRYPTION_KEY=supersecretvalue123\n' > "$BK/env.backup"
  printf 'hidden\n' > "$BK/sub/.hidden"
  printf 'pg   calcom\nSTATUS: COMPLETE\n' > "$BK/MANIFEST.txt"
  touch -d '2020-01-02 03:04:05' "$BK"
  SEALED="$BK.tar.gz.gpg"
}

# run ARGS...: run backup-seal.sh in the sandbox; sets OUT (stdout+stderr), RC.
run() { set +e; OUT="$(cd "$SB" && ./scripts/backup-seal.sh "$@" 2>&1)"; RC=$?; set -e; }
keygen() { run keygen; [ "$RC" -eq 0 ] || fail "setup: keygen" "$OUT"; }
# gpg_raw ARGS...: plain gpg with the sandbox passphrase, in a throwaway home.
gpg_raw() {
  local h; h="$(mktemp -d "$SB/gh.XXXXXX")"; chmod 700 "$h"
  local rc=0
  gpg --homedir "$h" --batch --yes --quiet --no-tty --pinentry-mode loopback \
      --passphrase-file "$SB/secrets/backup-passphrase" "$@" || rc=$?
  gpgconf --homedir "$h" --kill gpg-agent >/dev/null 2>&1 || true
  rm -rf "$h"
  return "$rc"
}
# seal_raw SRC_PARENT OUTFILE TAR_ARGS...: a hand-made sealed file (for hostile ones).
seal_raw() {
  local parent="$1" out="$2"; shift 2
  tar -C "$parent" -czf - "$@" | gpg_raw --symmetric --output "$out"
}
leftovers() { find "$SB/tmp" "$SB/backups" -maxdepth 1 \( -name 'donalabs-*' -o -name '.unseal.*' -o -name '*.tmp.*' -o -name '*.check.*' \) | wc -l | tr -d ' '; }
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# --- 1. keygen -----------------------------------------------------------------
new_sandbox
run keygen
eq "keygen exits 0" 0 "$RC"
PF="$SB/secrets/backup-passphrase"
check "keygen writes secrets/backup-passphrase" test -f "$PF"
eq "passphrase file is mode 600" 600 "$(mode "$PF")"
eq "passphrase is one 44-character line" "1 44" "$(wc -l < "$PF" | tr -d ' ') $(head -n1 "$PF" | tr -d '\n' | wc -c | tr -d ' ')"
check "keygen tells to keep the passphrase off-host" grep -q 'OFF this host' <<< "$OUT"
BEFORE="$(cat "$PF")"
run keygen
eq "keygen again exits 1" 1 "$RC"
eq "keygen never overwrites the passphrase" "$BEFORE" "$(cat "$PF")"
run keygen extra
eq "keygen with an argument is a usage error" 2 "$RC"

# --- 2. seal -------------------------------------------------------------------
run seal backups/20261201-030000
eq "seal exits 0" 0 "$RC"
check "seal writes backups/<ts>.tar.gz.gpg" test -f "$SEALED"
eq "sealed file is mode 600" 600 "$(mode "$SEALED")"
check "sealed file holds no plaintext secret" bash -c "! grep -aq supersecretvalue123 '$SEALED'"
check "sealed file is not a gzip/tar in clear" bash -c "! gzip -t '$SEALED' 2>/dev/null"
check "seal says it checked the copy" grep -q 'checked by decrypting it again' <<< "$OUT"
check "seal prints the sha256" grep -qE 'sha256 [0-9a-f]{64}' <<< "$OUT"
check "seal leaves the backup folder untouched" test -f "$BK/env.backup"
eq "no temporary files left after seal" 0 "$(leftovers)"

SUM="$(cksum < "$SEALED")"
run seal backups/20261201-030000
eq "seal refuses an existing output (exit 1)" 1 "$RC"
check "  ...and says so" grep -q 'already exists, not overwriting' <<< "$OUT"
eq "  ...and leaves it as it was" "$SUM" "$(cksum < "$SEALED")"

run seal backups/20261201-030000 --out "$SB/elsewhere.gpg"
eq "seal --out FILE exits 0" 0 "$RC"
check "seal --out writes FILE" test -f "$SB/elsewhere.gpg"
run seal backups/20261201-030000 --out=backups/rel.gpg
eq "seal --out=relative (from the cwd) exits 0" 0 "$RC"
check "  ...and writes it" test -f "$SB/backups/rel.gpg"
run seal backups/20261201-030000 --out "$SB/nope/x.gpg"
eq "seal --out into a missing folder exits 1" 1 "$RC"
run seal backups/20261201-030000 --out "$BK/inside.gpg"
eq "seal refuses an output inside the backup" 1 "$RC"
check "  ...and writes nothing there" test ! -e "$BK/inside.gpg"
LIST_BK="$(cd "$BK" && find . | sort)"
run seal backups/20261201-030000 --out backups/../backups/20261201-030000/dotdot.gpg
eq "seal refuses an output inside the backup reached through '..'" 1 "$RC"
check "  ...saying why" grep -q 'cannot be inside the backup' <<< "$OUT"
ln -s "$BK" "$SB/alias"
run seal backups/20261201-030000 --out alias/via-link.gpg
eq "seal refuses an output inside the backup reached through a symlink" 1 "$RC"
check "  ...saying why" grep -q 'cannot be inside the backup' <<< "$OUT"
rm -f "$SB/alias"
eq "  ...and the backup folder is untouched" "$LIST_BK" "$(cd "$BK" && find . | sort)"

# The read-back streams into tar -t: while it runs, the output folder holds only
# the encrypted temporary file, never a plaintext copy (it may be the off-host
# disk). A tar shim lists the output folder when tar reads the archive back.
mkdir "$SB/usb"
REAL_TAR="$(command -v tar)"
printf '%s\n' '#!/usr/bin/env bash' \
  "case \" \$* \" in *\" -tzf - \"*) ls -A '$SB/usb' > '$SB/usb-during-check' ;; esac" \
  "exec '$REAL_TAR' \"\$@\"" > "$SB/bin/tar"
chmod +x "$SB/bin/tar"
set +e; OUT="$(cd "$SB" && PATH="$SB/bin:$PATH" ./scripts/backup-seal.sh seal backups/20261201-030000 --out "$SB/usb/x.gpg" 2>&1)"; RC=$?; set -e
rm -f "$SB/bin/tar"
eq "seal --out to another disk exits 0" 0 "$RC"
check "  ...the read-back ran" test -f "$SB/usb-during-check"
check "  ...and only the encrypted temporary file was there meanwhile" grep -qx 'x\.gpg\.tmp\.[A-Za-z0-9]*' "$SB/usb-during-check"
eq "  ...nothing else" 1 "$(wc -l < "$SB/usb-during-check" | tr -d ' ')"

# incomplete / not a backup
INC="$SB/backups/20261202-030000"
mkdir -p "$INC"; printf 'x\n' > "$INC/a"; printf 'SKIP pg\nSTATUS: INCOMPLETE\n' > "$INC/MANIFEST.txt"
run seal backups/20261202-030000
eq "seal refuses an incomplete backup (exit 1)" 1 "$RC"
check "  ...names --allow-incomplete" grep -q -- '--allow-incomplete' <<< "$OUT"
check "  ...and writes nothing" test ! -e "$INC.tar.gz.gpg"
run seal backups/20261202-030000 --allow-incomplete
eq "seal --allow-incomplete seals it" 0 "$RC"
check "  ...with a warning" grep -q 'NOT complete' <<< "$OUT"
run verify backups/20261202-030000.tar.gz.gpg
eq "verify of an incomplete backup exits 0" 0 "$RC"
check "  ...but warns restore.sh will need --allow-incomplete" grep -q 'STATUS: INCOMPLETE' <<< "$OUT"

mkdir -p "$SB/backups/nomanifest"; printf 'x\n' > "$SB/backups/nomanifest/a"
run seal backups/nomanifest --allow-incomplete
eq "seal refuses a folder without MANIFEST.txt" 1 "$RC"
run seal backups/does-not-exist
eq "seal of a missing folder exits 1" 1 "$RC"

LNK="$SB/backups/20261203-030000"
mkdir -p "$LNK"; printf 'STATUS: COMPLETE\n' > "$LNK/MANIFEST.txt"; ln -s /etc/passwd "$LNK/link"
run seal backups/20261203-030000
eq "seal refuses a backup holding a link" 1 "$RC"
check "  ...and writes nothing" test ! -e "$LNK.tar.gz.gpg"
rm -rf "$LNK"

HL="$SB/backups/20261204-030000"
mkdir -p "$HL"; printf 'STATUS: COMPLETE\n' > "$HL/MANIFEST.txt"; printf 'x\n' > "$HL/a"; ln "$HL/a" "$HL/b"
run seal backups/20261204-030000
eq "seal refuses a backup holding a hard link (unseal would refuse it)" 1 "$RC"
check "  ...naming it" grep -q 'hard link' <<< "$OUT"
check "  ...and writes nothing" test ! -e "$HL.tar.gz.gpg"
rm -rf "$HL"

# The read-back check: a tar that silently leaves a file out (fault injected
# with a tar shim in the sandbox's bin/) must fail the seal, not leave a short copy.
REAL_TAR="$(command -v tar)"
printf '%s\n' '#!/usr/bin/env bash' \
  "case \" \$* \" in *\" -czf - \"*) exec '$REAL_TAR' --exclude=env.backup \"\$@\" ;; esac" \
  "exec '$REAL_TAR' \"\$@\"" > "$SB/bin/tar"
chmod +x "$SB/bin/tar"
set +e; OUT="$(cd "$SB" && PATH="$SB/bin:$PATH" ./scripts/backup-seal.sh seal backups/20261201-030000 --out "$SB/short.gpg" 2>&1)"; RC=$?; set -e
eq "seal fails if the sealed copy misses a file" 1 "$RC"
check "  ...says the copy does not match" grep -q 'does not hold exactly the files' <<< "$OUT"
check "  ...and writes nothing" test ! -e "$SB/short.gpg"
rm -f "$SB/bin/tar"

# The read-back must fail on a gpg failure even after gpg wrote the plaintext
# (what a failed integrity check looks like): a gpg shim that decrypts, then
# exits 2.
REAL_GPG="$(command -v gpg)"
printf '%s\n' '#!/usr/bin/env bash' \
  "case \" \$* \" in *\" --decrypt \"*) '$REAL_GPG' \"\$@\"; exit 2 ;; esac" \
  "exec '$REAL_GPG' \"\$@\"" > "$SB/bin/gpg"
chmod +x "$SB/bin/gpg"
set +e; OUT="$(cd "$SB" && PATH="$SB/bin:$PATH" ./scripts/backup-seal.sh seal backups/20261201-030000 --out "$SB/badmdc.gpg" 2>&1)"; RC=$?; set -e
rm -f "$SB/bin/gpg"
eq "seal fails if gpg fails reading the copy back" 1 "$RC"
check "  ...says it does not decrypt" grep -q 'does not decrypt' <<< "$OUT"
check "  ...and writes nothing" test ! -e "$SB/badmdc.gpg"

# A backup folder given through a symlink is sealed as the real folder.
ln -s "$BK" "$SB/latest-link"
run seal latest-link --out "$SB/via-link.gpg"
eq "seal through a symlink to the backup folder exits 0" 0 "$RC"
run verify "$SB/via-link.gpg"
check "  ...and holds the real folder" grep -q 'backup 20261201-030000' <<< "$OUT"
rm -f "$SB/latest-link"

# --latest: the newest COMPLETE folder, by mtime like backup.sh retention.
touch -d '2020-01-01' "$SB/backups/nomanifest"
touch -d '2021-01-01' "$BK"
touch -d '2022-01-01' "$INC"      # newer, but incomplete
rm -f "$SEALED"
run seal --latest
eq "seal --latest exits 0" 0 "$RC"
check "seal --latest skips the newer incomplete backup" grep -q 'newest complete backup: 20261201-030000' <<< "$OUT"
# A newer, complete copy of Open WebUI alone is not the stack's backup.
mkdir -p "$SB/backups/20261203-030000"
printf 'x\nscope open-webui\nSTATUS: COMPLETE\n' > "$SB/backups/20261203-030000/MANIFEST.txt"
run seal --latest --out "$SB/latest-full.gpg"
check "seal --latest skips a newer copy of one service" grep -q 'newest complete backup: 20261201-030000' <<< "$OUT"
rm -rf "$SB/backups/20261203-030000" "$SB/latest-full.gpg"
check "  ...and seals the complete one" test -f "$SEALED"
run seal --latest backups/20261201-030000
eq "seal --latest with a folder is a usage error" 2 "$RC"

new_sandbox; keygen
rm -rf "$BK"
run seal --latest
eq "seal --latest without a complete backup exits 1" 1 "$RC"

# --- 3. the passphrase file ------------------------------------------------------
new_sandbox
run seal backups/20261201-030000
eq "seal without a passphrase file exits 1" 1 "$RC"
check "  ...and points to keygen" grep -q 'backup-seal.sh keygen' <<< "$OUT"
check "  ...and writes nothing" test ! -e "$SEALED"
mkdir -p "$SB/secrets"
: > "$SB/secrets/backup-passphrase"
run seal backups/20261201-030000
eq "an empty passphrase file is refused" 1 "$RC"
printf 'a-long-enough-passphrase-0123\r\n' > "$SB/secrets/backup-passphrase"
run seal backups/20261201-030000
eq "a CRLF passphrase file is refused" 1 "$RC"
check "  ...naming the CR" grep -q 'CRLF' <<< "$OUT"
printf 'short\n' > "$SB/secrets/backup-passphrase"; chmod 600 "$SB/secrets/backup-passphrase"
run seal backups/20261201-030000
eq "a short passphrase still seals" 0 "$RC"
check "  ...with a warning" grep -q 'passphrase is short' <<< "$OUT"
rm -f "$SEALED"
printf 'a-long-enough-passphrase-0123\n' > "$SB/secrets/backup-passphrase"; chmod 644 "$SB/secrets/backup-passphrase"
run seal backups/20261201-030000
eq "a passphrase file readable by others still seals" 0 "$RC"
check "  ...with a chmod 600 warning" grep -q 'chmod 600' <<< "$OUT"
check "  ...and no warning about length" bash -c "! grep -q 'passphrase is short' <<< \"\$0\"" "$OUT"

# BACKUP_PASSPHRASE_FILE from .env (relative to the repo root), env wins over .env.
new_sandbox
mkdir -p "$SB/keys"
printf 'passphrase-from-dotenv-0123456789\n' > "$SB/keys/p1"; chmod 600 "$SB/keys/p1"
printf 'passphrase-from-environment-012345\n' > "$SB/keys/p2"; chmod 600 "$SB/keys/p2"
printf 'BACKUP_PASSPHRASE_FILE=keys/p1   # relative\r\n' > "$SB/.env"
run seal backups/20261201-030000
eq "BACKUP_PASSPHRASE_FILE from .env (CRLF, comment) is used" 0 "$RC"
set +e; OUT="$(cd "$SB" && BACKUP_PASSPHRASE_FILE="$SB/keys/p2" ./scripts/backup-seal.sh verify "$SEALED" 2>&1)"; RC=$?; set -e
eq "the environment overrides .env (other passphrase cannot open it)" 1 "$RC"
set +e; OUT="$(cd "$SB/backups" && BACKUP_PASSPHRASE_FILE="$SB/keys/p1" ../scripts/backup-seal.sh verify "$SEALED" 2>&1)"; RC=$?; set -e
eq "the right passphrase from the environment opens it" 0 "$RC"

# --- 4. verify / unseal ---------------------------------------------------------
new_sandbox; keygen
run seal backups/20261201-030000
run verify "$SEALED"
eq "verify exits 0" 0 "$RC"
check "verify reports STATUS: COMPLETE" grep -q 'STATUS: COMPLETE' <<< "$OUT"
check "verify counts the files" grep -q '(4 files)' <<< "$OUT"
eq "verify writes nothing" 0 "$(leftovers)"

mkdir "$SB/new-host"
run unseal "$SEALED" --into "$SB/new-host"
eq "unseal exits 0" 0 "$RC"
check "unseal output is identical to the original (hidden file, empty folder)" diff -r "$BK" "$SB/new-host/20261201-030000"
check "  ...the empty folder is there" test -d "$SB/new-host/20261201-030000/sub/empty"
eq "  ...folder mtime kept (retention order unchanged)" "$(stat -c %Y "$BK")" "$(stat -c %Y "$SB/new-host/20261201-030000")"
eq "  ...folder is mode 700" 700 "$(mode "$SB/new-host/20261201-030000")"
check "unseal names the restore command" grep -q 'scripts/restore.sh' <<< "$OUT"
eq "no temporary files left after unseal" 0 "$(find "$SB/new-host" -name '.unseal.*' | wc -l | tr -d ' ')"

SUM="$(cd "$SB/new-host" && find . -type f -exec cksum {} + | sort)"
run unseal "$SEALED" --into "$SB/new-host"
eq "unseal never overwrites an existing backup (exit 1)" 1 "$RC"
eq "  ...which is left as it was" "$SUM" "$(cd "$SB/new-host" && find . -type f -exec cksum {} + | sort)"
eq "  ...and no temporary folder is left" 0 "$(find "$SB/new-host" -name '.unseal.*' | wc -l | tr -d ' ')"

mv "$BK" "$SB/original"
run unseal "$SEALED"
eq "unseal defaults to backups/" 0 "$RC"
check "  ...as backups/<ts>" diff -r "$SB/original" "$BK"
rm -rf "$BK"; mv "$SB/original" "$BK"

run unseal "$SEALED" --into "$SB/missing"
eq "unseal into a missing folder exits 1" 1 "$RC"
run unseal "$SB/nothing.gpg"
eq "unseal of a missing file exits 1" 1 "$RC"

# Wrong passphrase, tampered, truncated: exit 1, nothing written.
printf 'a-different-passphrase-0123456789\n' > "$SB/wrong"; chmod 600 "$SB/wrong"
mkdir "$SB/dest"
set +e; OUT="$(cd "$SB" && BACKUP_PASSPHRASE_FILE="$SB/wrong" ./scripts/backup-seal.sh unseal "$SEALED" --into "$SB/dest" 2>&1)"; RC=$?; set -e
eq "unseal with the wrong passphrase exits 1" 1 "$RC"
check "  ...says why" grep -q 'wrong passphrase' <<< "$OUT"
eq "  ...and writes nothing" "" "$(ls -A "$SB/dest")"

cp "$SEALED" "$SB/tampered.gpg"
SIZE="$(wc -c < "$SB/tampered.gpg" | tr -d ' ')"
printf '\377' | dd of="$SB/tampered.gpg" bs=1 seek=$((SIZE - 30)) conv=notrunc 2>/dev/null
printf '\000' | dd of="$SB/tampered.gpg" bs=1 seek=$((SIZE - 31)) conv=notrunc 2>/dev/null
run verify "$SB/tampered.gpg"
eq "verify of a tampered file exits 1" 1 "$RC"
run unseal "$SB/tampered.gpg" --into "$SB/dest"
eq "unseal of a tampered file exits 1" 1 "$RC"
eq "  ...and writes nothing" "" "$(ls -A "$SB/dest")"

head -c $((SIZE / 2)) "$SEALED" > "$SB/truncated.gpg"
run unseal "$SB/truncated.gpg" --into "$SB/dest"
eq "unseal of a truncated file exits 1" 1 "$RC"
eq "  ...and writes nothing" "" "$(ls -A "$SB/dest")"

printf 'not gpg at all\n' > "$SB/junk.gpg"
run verify "$SB/junk.gpg"
eq "verify of a non-gpg file exits 1" 1 "$RC"

# --- 5. hostile sealed files ----------------------------------------------------
mkdir -p "$SB/evil"
hostile() { # NAME: unseal $SB/evil/NAME.gpg into an empty folder; must fail clean
  local d="$SB/dest-$1"
  mkdir "$d"
  run unseal "$SB/evil/$1.gpg" --into "$d"
  eq "hostile ($1): unseal exits 1" 1 "$RC"
  eq "hostile ($1): nothing written to the destination" "" "$(ls -A "$d")"
}
H="$SB/h"; mkdir -p "$H/ok"; printf 'STATUS: COMPLETE\n' > "$H/ok/MANIFEST.txt"

mkdir -p "$H/l/ok"; cp "$H/ok/MANIFEST.txt" "$H/l/ok/"; ln -s "$SB/outside" "$H/l/ok/link"
seal_raw "$H/l" "$SB/evil/symlink.gpg" ok
hostile symlink
check "hostile (symlink): says link" grep -q 'link or special file' <<< "$OUT"

mkdir -p "$H/two/ok" "$H/two/other"; cp "$H/ok/MANIFEST.txt" "$H/two/ok/"; printf 'x\n' > "$H/two/other/f"
seal_raw "$H/two" "$SB/evil/two-folders.gpg" ok other
hostile two-folders

mkdir -p "$H/nm/ok"; printf 'x\n' > "$H/nm/ok/f"
seal_raw "$H/nm" "$SB/evil/no-manifest.gpg" ok
hostile no-manifest
run verify "$SB/evil/no-manifest.gpg"
eq "hostile (no-manifest): verify exits 1" 1 "$RC"
check "  ...saying it is not a DonaLabs backup" grep -q 'not a DonaLabs backup' <<< "$OUT"

# setuid/setgid bits: unsealed (the archive is otherwise fine) but stripped, so
# a crafted file cannot drop a setuid program when unseal runs as root.
mkdir -p "$H/su/ok/g"; cp "$H/ok/MANIFEST.txt" "$H/su/ok/"
printf '#!/bin/sh\n' > "$H/su/ok/prog"; chmod 6755 "$H/su/ok/prog"; chmod 2755 "$H/su/ok/g"
seal_raw "$H/su" "$SB/evil/setuid.gpg" ok
mkdir "$SB/dest-setuid"
run unseal "$SB/evil/setuid.gpg" --into "$SB/dest-setuid"
eq "setuid member: unseal exits 0" 0 "$RC"
eq "  ...the file has no setuid/setgid bit" 755 "$(mode "$SB/dest-setuid/ok/prog")"
eq "  ...nor the folder a setgid bit" 755 "$(mode "$SB/dest-setuid/ok/g")"

printf 'x\n' > "$H/loose"
seal_raw "$H" "$SB/evil/loose-file.gpg" loose
hostile loose-file

# '..' and absolute member names, written with GNU tar's --transform / -P.
if grep -q 'GNU tar' <<< "$(tar --version 2>/dev/null)"; then
  printf 'x\n' > "$H/ok/x"
  tar -C "$H" -czf - --transform 's,^ok/x$,ok/../escaped,' ok | gpg_raw --symmetric --output "$SB/evil/dotdot.gpg"
  hostile dotdot
  check "hostile (dotdot): nothing escaped next to the destination" test ! -e "$SB/escaped"
  rm -f "$H/ok/x"
  printf 'x\n' > "$SB/abs-target"
  tar -czPf - -C "$H" ok "$SB/abs-target" | gpg_raw --symmetric --output "$SB/evil/absolute.gpg"
  rm -f "$SB/abs-target"
  hostile absolute
  check "hostile (absolute): the absolute path was not created" test ! -e "$SB/abs-target"
else
  echo "  skip  '..' and absolute-path archives need GNU tar"
fi

# --- 6. plain gpg can open it (no repository needed) -----------------------------
mkdir "$SB/plain"
check "plain gpg -d | tar -xz opens a sealed file" bash -c "$(declare -f gpg_raw); SB='$SB'; gpg_raw --decrypt '$SEALED' | tar -xzf - -C '$SB/plain'"
check "  ...with the same contents" diff -r "$BK" "$SB/plain/20261201-030000"

# --- 7. nothing left behind ------------------------------------------------------
eq "no temporary gpg home or work folder left in TMPDIR" 0 "$(find "$SB/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
if command -v pgrep >/dev/null 2>&1; then
  # Pattern built at run time so no command line here contains it literally.
  pat="gpg-agent.*${SB}/tm""p/donalabs-gpg"
  if pgrep -f -- "$pat" >/dev/null; then fail "no gpg-agent left running for a sandbox home" "$(pgrep -af -- "$pat")"
  else pass "no gpg-agent left running for a sandbox home"; fi
fi

# A long TMPDIR (agent socket path over the ~108-byte limit) must still work.
DEEP="$SB/tmp/$(printf 'd%.0s' {1..60})/$(printf 'e%.0s' {1..60})"
mkdir -p "$DEEP"
set +e; OUT="$(cd "$SB" && TMPDIR="$DEEP" ./scripts/backup-seal.sh verify "$SEALED" 2>&1)"; RC=$?; set -e
eq "a TMPDIR longer than a socket path still works" 0 "$RC"
eq "  ...and leaves no gpg home in /tmp" "$(find /tmp -maxdepth 1 -name 'donalabs-gpg.*' -newer "$SEALED" 2>/dev/null | wc -l | tr -d ' ')" 0
rm -rf "$SB/tmp/d"*

# --- 8. usage errors ---------------------------------------------------------------
for args in "" "bogus" "seal" "seal --nope" "seal a b" "verify" "verify a b" "unseal" "unseal --nope x" "unseal a b" "seal --out" "unseal x --into"; do
  # shellcheck disable=SC2086  # word-splitting ARGS is the point
  run $args
  eq "usage error exits 2: '${args}'" 2 "$RC"
done
run --help
eq "--help exits 0" 0 "$RC"
check "--help documents BACKUP_PASSPHRASE_FILE" grep -q BACKUP_PASSPHRASE_FILE <<< "$OUT"

# --- 9. backup.sh -> seal -> unseal -> restore.sh ---------------------------------
echo
echo "backup.sh -> seal -> unseal -> restore.sh (fake docker)"
new_sandbox; keygen
rm -rf "$BK"
mkdir -p "$SB/vols" "$SB/psql"
cat > "$SB/.env" <<'EOF'
CALCOM_DB_USER=calcom
CALCOM_DB_NAME=calendso
PLAUSIBLE_DB_USER=plausible
PLAUSIBLE_DB_NAME=plausible_db
PENPOT_DB_USER=penpot
PENPOT_DB_NAME=penpot
N8N_DB_USER=n8n
N8N_DB_NAME=n8n
EOF
for v in $ALL_VOLS; do mkdir -p "$SB/vols/$v"; echo "data of $v" > "$SB/vols/$v/data.txt"; done
export FAKE_RUNNING="$ALL_PG $ALL_APPS" FAKE_VOLUMES="$ALL_VOLS"
export FAKE_VOLUME_USERS="$VOLUME_USERS" FAKE_VOLROOT="$SB/vols" FAKE_PSQL_DIR="$SB/psql"
export FAKE_PGDUMP_FAIL="" FAKE_TAR_FAIL="" FAKE_PSQL_FAIL="" FAKE_STOP_FAIL="" FAKE_LOG="$SB/docker.log"
unset BACKUP_RETENTION RESTORE_KEEP_PREVIOUS

set +e; OUT="$(cd "$SB" && PATH="$SB/bin:$PATH" ./backup.sh 2>&1)"; RC=$?; set -e
eq "backup.sh made a complete backup" 0 "$RC"
REAL="$(find "$SB/backups" -mindepth 1 -maxdepth 1 -type d | head -1)"
run seal --latest
eq "seal --latest seals it" 0 "$RC"
cp "$REAL.tar.gz.gpg" "$SB/offsite.gpg"
rm -rf "$REAL" "$REAL.tar.gz.gpg"
for v in $ALL_VOLS; do echo "LOST" > "$SB/vols/$v/data.txt"; done
run unseal "$SB/offsite.gpg"
eq "unseal of the off-site copy exits 0" 0 "$RC"
check "  ...back as backups/<ts>" test -f "$REAL/MANIFEST.txt"
set +e; OUT="$(cd "$SB" && PATH="$SB/bin:$PATH" ./scripts/restore.sh "$REAL" 2>&1 <<< yes)"; RC=$?; set -e
eq "restore.sh restores the unsealed backup (exit 0)" 0 "$RC"
bad=0
for v in $ALL_VOLS; do [ "$(cat "$SB/vols/$v/data.txt")" = "data of $v" ] || bad=1; done
eq "every volume holds its backed-up data again" 0 "$bad"

echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
