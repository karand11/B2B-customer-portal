#!/usr/bin/env bash
# Nightly backup for the server (Phase 8): back up, ENCRYPT, prune old ones, optionally copy off the host.
#
#   ops/backup/nightly.sh            (cron: ops/server/cron/portal; settings from BACKUP_ENV_FILE, default /etc/portal/backup.env)
#
# Settings (environment or BACKUP_ENV_FILE):
#   PGHOST PGUSER PGPASSWORD PGDATABASE   the connection backup.sh uses (a role that can read every table)
#   OUT_DIR                               where backup sets are kept (outside the repository, owner-only)
#   STORAGE_DIR                           private quote files (default api/storage/app/private/quotes)
#   BACKUP_AGE_RECIPIENT                  an `age` public key (age1...): the dump and the file archive are encrypted to it.
#                                         The matching PRIVATE key is NOT kept on this server (docs/ops/backup.md).
#   ALLOW_PLAINTEXT_BACKUP=1              only for a throwaway test: without a recipient the script refuses to keep plaintext
#   RETENTION_DAYS                        delete backup sets older than this (default 14); NIGHTLY_NO_PRUNE=1 skips pruning
#   (the file is read as plain KEY=VALUE lines, never run as a shell script: `$` and quotes in values are literal)
#   OFFSITE_CMD                           optional shell command run after the set is written, with BACKUP_DIR set to the new
#                                         set (only ENCRYPTED files are ever there), e.g. `rclone copy "$BACKUP_DIR" remote:portal/$(basename "$BACKUP_DIR")`
#
# Result: $OUT_DIR/<ts>/{<ts>.dump.age, <ts>-files.tar.gz.age, <ts>.sha256}. The checksum file covers the PLAINTEXT, so
# restore = `age -d` both files into one directory, then ops/backup/restore.sh (which verifies the checksum).
# The age TOOL is an OS package on the server (apt install age), not a project dependency.
set -euo pipefail
umask 077

# load_env FILE: read KEY=VALUE lines into the environment WITHOUT shell evaluation (a `$`, `;` or backtick in a password
# or in OFFSITE_CMD is literal text; surrounding single or double quotes are removed).
load_env() {
  local f="$1" line k v
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|\#*) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    case "$k" in ''|*[!A-Za-z0-9_]*) echo "ERROR: bad line in $f (expected KEY=VALUE)" >&2; return 1 ;; esac
    case "$v" in \"*\") v="${v#\"}"; v="${v%\"}" ;; \'*\') v="${v#\'}"; v="${v%\'}" ;; esac
    export "$k=$v"
  done < "$f"
}

env_file="${BACKUP_ENV_FILE:-/etc/portal/backup.env}"
if [ -f "$env_file" ]; then load_env "$env_file" || exit 1; fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "nightly: ERROR: $*" >&2; exit 1; }
: "${OUT_DIR:?set OUT_DIR in $env_file}"
: "${PGDATABASE:?set PGDATABASE in $env_file}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
case "$RETENTION_DAYS" in ''|*[!0-9]*) die "RETENTION_DAYS must be a whole number" ;; esac

if [ -z "${BACKUP_AGE_RECIPIENT:-}" ] && [ "${ALLOW_PLAINTEXT_BACKUP:-0}" != "1" ]; then
  die "BACKUP_AGE_RECIPIENT is not set: refusing to keep an unencrypted backup (ALLOW_PLAINTEXT_BACKUP=1 overrides, for tests only)"
fi
if [ -n "${BACKUP_AGE_RECIPIENT:-}" ]; then
  command -v age >/dev/null || die "age is not installed (apt install age)"
  case "$BACKUP_AGE_RECIPIENT" in age1*) ;; *) die "BACKUP_AGE_RECIPIENT must be an age public key (age1...)" ;; esac
fi

mkdir -p "$OUT_DIR"; chmod 700 "$OUT_DIR" 2>/dev/null || true
# A run killed hard (OOM, reboot) skips the trap below and would leave PLAINTEXT behind: remove stale work directories first.
find "$OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '.work.*' -mmin +120 -exec rm -rf {} + 2>/dev/null || true
work="$(mktemp -d "$OUT_DIR/.work.XXXXXX")"
trap 'rm -rf "$work"' EXIT   # plaintext never outlives the run, success or failure

OUT_DIR="$work" bash "$HERE/backup.sh" >"$work/backup.log" 2>&1 || { cat "$work/backup.log" >&2; die "backup.sh failed"; }
dump="$(ls "$work"/*.dump)"; files="$(ls "$work"/*-files.tar.gz)"; sums="$(ls "$work"/*.sha256)"
ts="$(basename "$dump" .dump)"
final="$OUT_DIR/$ts"
mkdir -p "$final"
ok=0; trap 'rm -rf "$work"; [ "$ok" = "1" ] || rm -rf "$final"' EXIT

if [ -n "${BACKUP_AGE_RECIPIENT:-}" ]; then
  age -r "$BACKUP_AGE_RECIPIENT" -o "$final/$ts.dump.age" "$dump"
  age -r "$BACKUP_AGE_RECIPIENT" -o "$final/$ts-files.tar.gz.age" "$files"
else
  echo "nightly: WARNING: keeping PLAINTEXT backup (ALLOW_PLAINTEXT_BACKUP=1)" >&2
  cp "$dump" "$files" "$final/"
fi
cp "$sums" "$final/"
chmod 600 "$final"/*; chmod 700 "$final"
ok=1
echo "nightly: wrote $final"

if [ -n "${OFFSITE_CMD:-}" ]; then
  env -u PGPASSWORD BACKUP_DIR="$final" bash -c "$OFFSITE_CMD" || die "the off-host copy failed (the local set is kept)"
  echo "nightly: off-host copy ok"
fi

if [ "${NIGHTLY_NO_PRUNE:-0}" != "1" ]; then
  # Only directories named like a backup set (20261128T023000Z) are ever deleted.
  find "$OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '20??????T??????Z' -mtime +"$RETENTION_DAYS" -print -exec rm -rf {} + | sed 's/^/nightly: pruned /'
fi
