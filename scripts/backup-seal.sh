#!/usr/bin/env bash
# =============================================================================
# DonaLabs — seal a backup (encrypt it into one file) to keep a copy off-host
#
#   ./scripts/backup-seal.sh keygen
#   ./scripts/backup-seal.sh seal backups/<timestamp> [--out FILE] [--allow-incomplete]
#   ./scripts/backup-seal.sh seal --latest [--out FILE]
#   ./scripts/backup-seal.sh verify FILE
#   ./scripts/backup-seal.sh unseal FILE [--into DIR]
#
#   keygen   create the passphrase file (random, mode 0600); never overwrites.
#   seal     tar + gzip + encrypt a backup folder into backups/<timestamp>.tar.gz.gpg
#            (or --out FILE), then decrypt it again to check that it holds
#            exactly the folder's files. Refuses an incomplete backup unless
#            --allow-incomplete. --latest picks the newest COMPLETE full backup.
#   verify   decrypt FILE and check it (passphrase, integrity, contents); writes
#            nothing.
#   unseal   decrypt FILE into DIR (default: backups/) as <timestamp>/, ready for
#            ./scripts/restore.sh backups/<timestamp>. Never overwrites a folder.
#
#   BACKUP_PASSPHRASE_FILE  (env or .env) the passphrase file; its first line is
#                           the passphrase. Default: secrets/backup-passphrase.
#
# Encryption is GnuPG symmetric (AES-256, SHA-512 iterated-and-salted S2K, MDC
# integrity check), so any host with `gpg` can open a sealed file, even without
# this repository. A backup holds env.backup, i.e. EVERY key of the platform:
# keep the passphrase somewhere that does not live on this host (Vaultwarden is
# inside the backup, so it cannot be the only place).
#
# Exit status: 0 on success, 1 on failure, 2 on a usage error. Nothing is left
# half-written: output goes to a temporary name and is renamed at the end.
# =============================================================================
set -euo pipefail
. "$(dirname "$0")/lib.sh"

usage() { sed -n '4,30p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() { err "$1"; err "run with --help for usage"; exit 2; }

BACKUPS_DIR="${DONALABS_ROOT}/backups"
SUFFIX=".tar.gz.gpg"
# A backup folder name: what backup.sh creates (YYYYmmdd-HHMMSS) or any plain
# name. Anything else in a sealed file's top level is refused when unsealing.
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

# --- passphrase ---------------------------------------------------------------
# BACKUP_PASSPHRASE_FILE from the environment, then from .env (if there is one:
# unsealing on a new host usually happens before any .env exists), then the
# default. A relative path is relative to the repo root, like the scripts' cwd.
passphrase_file() {
  local f="${BACKUP_PASSPHRASE_FILE:-}"
  if [ -z "$f" ] && [ -f "$ENV_FILE" ]; then
    f="$(env_get "$ENV_FILE" BACKUP_PASSPHRASE_FILE)" || f=""
  fi
  f="${f:-secrets/backup-passphrase}"
  case "$f" in /*) ;; *) f="${DONALABS_ROOT}/${f}" ;; esac
  printf '%s' "$f"
}

# check_passphrase FILE: usable passphrase file, or exit 1 with the reason.
# Messages go to stderr: callers may run inside $(...).
check_passphrase() {
  local f="$1" first="" mode
  if [ ! -e "$f" ]; then
    err "passphrase file not found: $f"
    err "create one with: ./scripts/backup-seal.sh keygen (or set BACKUP_PASSPHRASE_FILE)"
    exit 1
  fi
  { [ -f "$f" ] && [ -r "$f" ]; } || { err "passphrase file is not a readable regular file: $f"; exit 1; }
  IFS= read -r first < "$f" || true
  # gpg would use the CR of a CRLF file as part of the passphrase; refuse it so a
  # file edited on Windows cannot seal with a passphrase nobody can type.
  if [[ "$first" == *$'\r' ]]; then
    err "passphrase file has a CRLF line ending; gpg would keep the CR. Convert it to LF: $f"
    exit 1
  fi
  [ -n "$first" ] || { err "passphrase file is empty (the passphrase is its first line): $f"; exit 1; }
  [ "${#first}" -ge 20 ] || warn "the passphrase is short (${#first} characters); keygen makes a 44-character one"
  mode="$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f" 2>/dev/null || echo '')"
  case "$mode" in
    ''|*00) ;;
    *) warn "passphrase file is readable by other users (mode $mode): chmod 600 $f" ;;
  esac
} >&2

# --- gpg in a throwaway home ----------------------------------------------------
# A private GNUPGHOME: nothing is read from or written to the operator's keyring,
# and no passphrase is cached in their agent. Removed (and its agent stopped) on
# exit.
GPG_HOME=""
TMP_PATHS=()
cleanup() {
  if [ -n "$GPG_HOME" ] && [ -d "$GPG_HOME" ]; then
    gpgconf --homedir "$GPG_HOME" --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf "$GPG_HOME"
  fi
  [ "${#TMP_PATHS[@]}" -eq 0 ] || rm -rf "${TMP_PATHS[@]}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

gpg_init() {
  command -v gpg >/dev/null 2>&1 || { err "gpg (GnuPG 2.2.7+) is required: apt install gnupg"; exit 1; }
  local base="${TMPDIR:-/tmp}"
  # If gpg starts gpg-agent (GnuPG 2.4 does not for this loopback, no-cache
  # use; other versions may), its sockets go in the home folder when
  # /run/user/<uid> does not exist, and a Unix socket path is limited to ~108
  # bytes: a long TMPDIR would make the agent fail to start. Use /tmp then.
  [ "${#base}" -le 60 ] || base=/tmp
  GPG_HOME="$(mktemp -d "${base%/}/donalabs-gpg.XXXXXX")"
  chmod 700 "$GPG_HOME"
}

# gpg_q PASSFILE ARGS...: batch gpg, passphrase from the file (never on argv).
gpg_q() {
  local pf="$1"; shift
  gpg --homedir "$GPG_HOME" --batch --yes --quiet --no-tty --no-symkey-cache \
      --pinentry-mode loopback --passphrase-file "$pf" "$@"
}

# decrypt_to FILE PASSFILE OUT: decrypt FILE into OUT. gpg writes plaintext as it
# goes and only reports a failed integrity check at the end, so OUT is only
# trustworthy when this returns 0; callers delete it otherwise.
decrypt_to() {
  if ! gpg_q "$2" --output "$3" --decrypt "$1" 2>"$GPG_HOME/decrypt.err"; then
    err "cannot decrypt $1: wrong passphrase, or the file is damaged or was tampered with"
    sed 's/^/    /' "$GPG_HOME/decrypt.err" >&2 || true
    rm -f "$3"
    return 1
  fi
}

# check_listing TARGZ: the archive must hold exactly one top-level folder with a
# plain name, only regular files and folders inside it, no absolute paths and no
# '..'. Prints the folder name. A sealed file comes from off-host storage, so it
# is treated as untrusted before anything is extracted from it.
check_listing() {
  local tgz="$1" path top="" first types
  types="$(tar -tvzf "$tgz" 2>/dev/null | cut -c1)" \
    || { err "the decrypted archive is not a readable tar.gz"; return 1; }
  [ -n "$types" ] || { err "the sealed archive is empty"; return 1; }
  # First character of `tar -tv` (GNU and BSD alike): - file, d folder.
  if grep -qv '^[-d]$' <<< "$types"; then
    err "the sealed archive holds a link or special file, refused"
    return 1
  fi
  while IFS= read -r path; do
    path="${path%/}"
    case "$path" in
      /*) err "absolute path in the sealed archive, refused: $path"; return 1 ;;
    esac
    case "/$path/" in
      */../*|*/./*) err "'..' or '.' in a path of the sealed archive, refused: $path"; return 1 ;;
    esac
    first="${path%%/*}"
    [[ "$first" =~ $NAME_RE ]] || { err "unexpected top-level name in the sealed archive: $first"; return 1; }
    if [ -z "$top" ]; then top="$first"
    elif [ "$first" != "$top" ]; then
      err "the sealed archive holds more than one top-level folder ($top, $first)"; return 1
    fi
  done < <(tar -tzf "$tgz")
  grep -qx "$top/MANIFEST.txt" <<< "$(tar -tzf "$tgz" | sed 's:/$::')" \
    || { err "the sealed archive has no $top/MANIFEST.txt: not a DonaLabs backup"; return 1; }
  printf '%s' "$top"
}

# file_list DIR_PARENT NAME: sorted list of NAME's entries as tar names them.
file_list() { ( cd "$1" && find "$2" -print | LC_ALL=C sort ); }

# --- commands -------------------------------------------------------------------
cmd_keygen() {
  [ "$#" -eq 0 ] || die_usage "keygen takes no arguments"
  local pf; pf="$(passphrase_file)"
  if [ -e "$pf" ]; then
    err "passphrase file already exists, not overwriting it: $pf"
    err "(files sealed with it can only be opened with it)"
    exit 1
  fi
  command -v openssl >/dev/null 2>&1 || { err "openssl is required"; exit 1; }
  (umask 077 && mkdir -p "$(dirname "$pf")")
  local tmp; tmp="$(umask 077 && mktemp "$pf.tmp.XXXXXX")"
  TMP_PATHS+=("$tmp")
  openssl rand -base64 33 > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$pf"
  ok "passphrase written to $pf (mode 600)"
  warn "store this passphrase OFF this host as well (e.g. your own password manager):"
  warn "without it, sealed backups cannot be opened, and Vaultwarden is inside them."
}

cmd_seal() {
  local src="" out="" allow_incomplete=0 latest=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --out) [ "$#" -ge 2 ] || die_usage "--out needs a file"; out="$2"; shift ;;
      --out=*) out="${1#--out=}" ;;
      --allow-incomplete) allow_incomplete=1 ;;
      --latest) latest=1 ;;
      -*) die_usage "unknown option for seal: $1" ;;
      *) [ -z "$src" ] || die_usage "only one backup folder, got '$src' and '$1'"; src="$1" ;;
    esac
    shift
  done
  if [ "$latest" -eq 1 ]; then
    [ -z "$src" ] || die_usage "give a backup folder or --latest, not both"
    local d
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      # A copy of Open WebUI alone (backup.sh --only) is not the stack's backup.
      if backup_is_complete "$d" && [ -z "$(backup_scope "$d")" ]; then src="${d%/}"; break; fi
    done < <(ls -1dt "$BACKUPS_DIR"/*/ 2>/dev/null)
    [ -n "$src" ] || { err "no complete backup found in $BACKUPS_DIR"; exit 1; }
    info "newest complete backup: $(basename "$src")"
  fi
  [ -n "$src" ] || die_usage "seal needs a backup folder (or --latest)"
  [ -d "$src" ] || { err "not a folder: $src"; exit 1; }
  # Physical path (-P): the "output inside the backup" check below compares
  # paths, so neither may go through a symlink or '..'.
  src="$(cd "$src" && pwd -P)"
  local name parent
  name="$(basename "$src")"; parent="$(dirname "$src")"
  [[ "$name" =~ $NAME_RE ]] || { err "unexpected backup folder name: $name"; exit 1; }
  [ -f "$src/MANIFEST.txt" ] || { err "$src has no MANIFEST.txt: not a backup made by ./backup.sh"; exit 1; }
  if ! backup_is_complete "$src"; then
    if [ "$allow_incomplete" -eq 1 ]; then
      warn "backup is NOT complete (STATUS: $(backup_status "$src" || true)); sealing it anyway (--allow-incomplete)"
    else
      err "backup is NOT complete (MANIFEST.txt does not end in STATUS: COMPLETE): $src"
      err "seal it anyway with --allow-incomplete"
      exit 1
    fi
  fi
  # Something tar cannot store as a plain file or folder: a symlink, a special
  # file, or a file with several hard links (tar stores the second one as a
  # link, which unseal refuses). backup.sh never writes any of them.
  if [ -n "$(find "$src" \( \( ! -type f ! -type d \) -o \( -type f -links +1 \) \) -print -quit)" ]; then
    err "$src holds something other than plain files and folders (a symlink, a hard link?); backup.sh never writes one"
    exit 1
  fi

  out="${out:-${parent}/${name}${SUFFIX}}"
  [ -d "$(dirname "$out")" ] || { err "output folder does not exist: $(dirname "$out")"; exit 1; }
  out="$(cd "$(dirname "$out")" && pwd -P)/$(basename "$out")"
  case "$out/" in "$src"/*) err "the output cannot be inside the backup it seals: $out"; exit 1 ;; esac
  [ ! -e "$out" ] || { err "already exists, not overwriting: $out"; exit 1; }

  local pf; pf="$(passphrase_file)"
  check_passphrase "$pf"
  gpg_init

  local tmp; tmp="$(umask 077 && mktemp "$out.tmp.XXXXXX")"
  TMP_PATHS+=("$tmp")
  info "sealing $name ($(du -sh "$src" | cut -f1)) ..."
  # tar | gpg: pipefail makes a failure of either one fail the step.
  if ! tar -C "$parent" -czf - "$name" | gpg_q "$pf" --symmetric --cipher-algo AES256 \
        --s2k-mode 3 --s2k-digest-algo SHA512 --s2k-count 65011712 \
        --compress-algo none --output "$tmp"; then
    err "sealing failed; nothing written"
    exit 1
  fi

  # Read it back: the passphrase opens it and it holds exactly the folder. It is
  # streamed into `tar -t`, so no plaintext is written next to the output (which
  # may be the off-host disk). pipefail: a gpg failure (bad MDC) fails the step.
  local listing
  if ! listing="$(gpg_q "$pf" --decrypt "$tmp" 2>"$GPG_HOME/decrypt.err" \
                  | tar -tzf - | sed 's:/$::' | LC_ALL=C sort)"; then
    err "the sealed copy does not decrypt; nothing written"
    sed 's/^/    /' "$GPG_HOME/decrypt.err" >&2 || true
    exit 1
  fi
  if [ "$listing" != "$(file_list "$parent" "$name")" ]; then
    err "the sealed copy does not hold exactly the files of $name; nothing written"
    exit 1
  fi

  chmod 600 "$tmp"
  # Checked again right before the rename: sealing can take minutes.
  [ ! -e "$out" ] || { err "already exists, not overwriting: $out"; exit 1; }
  mv "$tmp" "$out"
  local sum=""
  if command -v sha256sum >/dev/null 2>&1; then sum="$(sha256sum "$out" | cut -d' ' -f1)"
  elif command -v shasum >/dev/null 2>&1; then sum="$(shasum -a 256 "$out" | cut -d' ' -f1)"; fi
  ok "sealed: $out ($(du -h "$out" | cut -f1)), checked by decrypting it again"
  [ -z "$sum" ] || info "sha256 $sum  (compare it after copying the file off-host)"
  info "copy it off-host; backup.sh retention does NOT prune sealed files."
}

# open_sealed FILE WORKDIR: decrypt FILE into WORKDIR/plain.tar.gz and check
# it; sets SEALED_NAME to the backup folder it holds. Runs in this shell (not in
# $(...)) so the gpg home it creates is removed by the EXIT trap.
SEALED_NAME=""
open_sealed() {
  local file="$1" work="$2" pf
  { [ -f "$file" ] && [ -r "$file" ]; } || { err "not a readable file: $file"; exit 1; }
  pf="$(passphrase_file)"
  check_passphrase "$pf"
  gpg_init
  decrypt_to "$file" "$pf" "$work/plain.tar.gz" || exit 1
  SEALED_NAME="$(check_listing "$work/plain.tar.gz")" || exit 1
}

cmd_verify() {
  [ "$#" -eq 1 ] || die_usage "verify takes exactly one sealed file"
  local work name
  work="$(mktemp -d "${TMPDIR:-/tmp}/donalabs-verify.XXXXXX")"
  TMP_PATHS+=("$work")
  open_sealed "$1" "$work"
  name="$SEALED_NAME"
  local st=""
  st="$(tar -xzOf "$work/plain.tar.gz" "$name/MANIFEST.txt" | sed -n 's/^STATUS: //p' | tail -n 1 | tr -d '\r')"
  ok "$1 opens with the passphrase and is intact: backup $name ($(tar -tzf "$work/plain.tar.gz" | grep -vc '/$') files)"
  if [ "$st" = "COMPLETE" ]; then ok "its MANIFEST.txt says STATUS: COMPLETE"
  else warn "its MANIFEST.txt says STATUS: ${st:-<none>} (restore.sh will need --allow-incomplete)"; fi
}

cmd_unseal() {
  local file="" into=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --into) [ "$#" -ge 2 ] || die_usage "--into needs a folder"; into="$2"; shift ;;
      --into=*) into="${1#--into=}" ;;
      -*) die_usage "unknown option for unseal: $1" ;;
      *) [ -z "$file" ] || die_usage "only one sealed file, got '$file' and '$1'"; file="$1" ;;
    esac
    shift
  done
  [ -n "$file" ] || die_usage "unseal needs a sealed file"
  into="${into:-$BACKUPS_DIR}"
  [ -d "$into" ] || { err "destination folder does not exist: $into"; exit 1; }
  into="$(cd "$into" && pwd)"

  # Work inside the destination so the final step is a rename on one filesystem.
  local work name
  work="$(mktemp -d "$into/.unseal.XXXXXX")"
  TMP_PATHS+=("$work")
  chmod 700 "$work"
  open_sealed "$file" "$work"
  name="$SEALED_NAME"
  [ ! -e "$into/$name" ] || { err "already exists, not overwriting: $into/$name"; exit 1; }

  mkdir "$work/x"
  tar -xzf "$work/plain.tar.gz" -C "$work/x" --no-same-owner \
    || { err "extracting failed; nothing written"; exit 1; }
  [ -f "$work/x/$name/MANIFEST.txt" ] || { err "extracted backup has no MANIFEST.txt; nothing written"; exit 1; }
  # As root, tar keeps setuid/setgid bits; a backup never needs them, and a
  # crafted file would otherwise drop a setuid-root program on this host.
  chmod -R ug-s "$work/x/$name"
  chmod 700 "$work/x/$name"
  [ ! -e "$into/$name" ] || { err "already exists, not overwriting: $into/$name"; exit 1; }
  mv "$work/x/$name" "$into/$name"

  ok "unsealed into $into/$name"
  if backup_is_complete "$into/$name"; then
    info "restore it with: ./scripts/restore.sh $into/$name"
  else
    warn "its MANIFEST.txt is not STATUS: COMPLETE; restore.sh will need --allow-incomplete"
  fi
  info "env.backup inside it holds the backup's keys: see the README section on restoring."
}

# --- main -------------------------------------------------------------------------
[ "$#" -gt 0 ] || { usage; exit 2; }
cmd="$1"; shift
case "$cmd" in
  keygen) cmd_keygen "$@" ;;
  seal)   cmd_seal "$@" ;;
  verify) cmd_verify "$@" ;;
  unseal) cmd_unseal "$@" ;;
  -h|--help|help) usage ;;
  *) die_usage "unknown command: $cmd" ;;
esac
