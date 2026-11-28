#!/usr/bin/env bash
# Deploy one release on the server (Phase 8). Run as the deploy user, on the server:
#
#   ops/deploy/deploy.sh <release.tar.gz> [release-id]
#
# The tarball holds the repository's api/ (with vendor/ NOT included), web/ (the BUILT SPA, i.e. the contents of web/dist) and ops/.
# Layout (PORTAL_ROOT, default /srv/portal):
#   releases/<id>/{api,web,ops}   one directory per release (the last KEEP_RELEASES are kept)
#   shared/.env                   the secret production environment (never in git)
#   shared/storage                logs, private quote files, fonts, framework cache: survives releases
#   current -> releases/<id>      switched LAST, atomically
#
# Order (any failure before the switch leaves the running release untouched):
#   1 unpack  2 link shared  3 composer install --no-dev  4 portal:check-config  5 PRE-DEPLOY BACKUP
#   6 migrate as the OWNER role  7 re-run ops/db/roles.sql + check-grants.sql  7b seed roles/categories
#   8 caches (no owner credentials in them)  9 portal:health  10 switch `current` (remember `previous`)
#   11 reload PHP-FPM  12 queue:restart  13 prune old releases
# Migrations are forward-only: rollback.sh restores the previous CODE; a bad migration is undone by restoring the step-5 backup
# (docs/DEPLOY.md). The FIRST deploy of the Phase 7 code ends every existing session (old sessions carry no epoch): announce it.
#
# Environment (all optional unless marked):
#   PORTAL_ROOT          /srv/portal
#   PHP_BIN, COMPOSER_BIN  php, composer
#   RELOAD_CMD           command that reloads PHP-FPM, default `sudo systemctl reload php8.3-fpm` ("true" in the local rig)
#   SKIP_BACKUP=1        skip step 5 (rig only; production refuses it)
#   MIGRATE_ENV_FILE     file with DB_USERNAME/DB_PASSWORD of the OWNER role (required): kept outside shared/.env
#   ROLES_ENV_FILE       file with OWNER_PASSWORD/APP_PASSWORD/PG* of a role allowed to run roles.sql (required)
#   BACKUP_ENV_FILE      file with PGHOST/PGUSER/PGPASSWORD/PGDATABASE/OUT_DIR for backup.sh (default /etc/portal/backup.env)
set -euo pipefail
# 002: files created here (releases, logs, caches) must stay writable for the group www-data, which runs PHP-FPM and the worker.
umask 002

tarball="${1:?usage: deploy.sh <release.tar.gz> [release-id]}"
id="${2:-$(date -u +%Y%m%d%H%M%S)}"
case "$id" in *[!a-zA-Z0-9._-]*|"") echo "ERROR: release id may only contain letters, digits, dot, dash, underscore" >&2; exit 2 ;; esac
[ -f "$tarball" ] || { echo "ERROR: no such file: $tarball" >&2; exit 2; }

ROOT="${PORTAL_ROOT:-/srv/portal}"
PHP="${PHP_BIN:-php}"
COMPOSER="${COMPOSER_BIN:-composer}"
RELOAD="${RELOAD_CMD:-sudo systemctl reload php8.3-fpm}"
KEEP="${KEEP_RELEASES:-5}"
rel="$ROOT/releases/$id"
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
log() { echo "[deploy $id] $*"; }
die() { echo "[deploy $id] ERROR: $*" >&2; exit 1; }

[ -f "$ROOT/shared/.env" ] || die "$ROOT/shared/.env is missing (copy docs/ops/env.production.example and fill it in; docs/DEPLOY.md)"
[ -d "$ROOT/shared/storage" ] || die "$ROOT/shared/storage is missing (docs/DEPLOY.md: server set-up)"
[ ! -e "$rel" ] || die "release $id already exists"
[ -n "${MIGRATE_ENV_FILE:-}" ] && [ -f "$MIGRATE_ENV_FILE" ] || die "set MIGRATE_ENV_FILE to a file holding the OWNER role DB_USERNAME/DB_PASSWORD"
[ -n "${ROLES_ENV_FILE:-}" ] && [ -f "$ROLES_ENV_FILE" ] || die "set ROLES_ENV_FILE to a file holding OWNER_PASSWORD, APP_PASSWORD and the PG* connection for roles.sql"
if [ "${SKIP_BACKUP:-0}" = "1" ] && grep -Eq "^APP_ENV=[\"']?(production|prod|live)\b" "$ROOT/shared/.env"; then die "SKIP_BACKUP=1 is refused in production"; fi

# One deploy at a time (also keeps a deploy and a rollback from interleaving).
exec 9>"$ROOT/shared/deploy.lock"
flock -n 9 || die "another deploy or rollback is running"

# A half-built release directory must not stay behind.
ok=0
trap '[ "$ok" = "1" ] || { log "FAILED: the running release is untouched; removing the unfinished $rel"; rm -rf "$rel"; }' EXIT

log "1 unpack"
mkdir -p "$rel"
tar -xzf "$tarball" -C "$rel"
for d in api web ops; do [ -d "$rel/$d" ] || die "the tarball has no $d/ directory"; done
# PHP-FPM and Nginx run as www-data and must be able to read the release: the group is fixed here, not left to directory modes.
chgrp -R www-data "$rel" 2>/dev/null || die "cannot give the release to group www-data (the deploy user must be in that group: docs/DEPLOY.md section 1)"
chmod -R g+rX,g-w,o-rwx "$rel"   # www-data may READ the code, never write it (a writable release is a path to the deploy user)

log "2 link shared files"
rm -rf "$rel/api/storage"
ln -s "$ROOT/shared/storage" "$rel/api/storage"
ln -s "$ROOT/shared/.env" "$rel/api/.env"
mkdir -p "$rel/api/bootstrap/cache"

log "3 composer install (no dev)"
( cd "$rel/api" && "$COMPOSER" install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress )

log "4 portal:check-config (refuses an unsafe configuration)"
( cd "$rel/api" && "$PHP" artisan portal:check-config )

if [ "${SKIP_BACKUP:-0}" = "1" ]; then
  log "5 pre-deploy backup SKIPPED (SKIP_BACKUP=1)"
else
  log "5 pre-deploy backup"
  NIGHTLY_NO_PRUNE=1 bash "$(dirname "${BASH_SOURCE[0]}")/../backup/nightly.sh" >/dev/null || die "the pre-deploy backup failed: not deploying"
fi

log "6 migrate as the owner role"
( load_env "$MIGRATE_ENV_FILE" && cd "$rel/api" && "$PHP" artisan migrate --force )

log "7 re-run roles.sql, then verify the grants (a lost revoke fails the deploy)"
( load_env "$ROLES_ENV_FILE"
  psql -X -q -v ON_ERROR_STOP=1 -d "${PGDATABASE:?PGDATABASE missing in ROLES_ENV_FILE}" -f "$rel/ops/db/roles.sql" >/dev/null
  psql -X -q -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f "$rel/ops/db/check-grants.sql" )

log "7b seed roles and categories (idempotent; never the demo seeders)"
( cd "$rel/api" && "$PHP" artisan db:seed --class=RolesSeeder --force && "$PHP" artisan db:seed --class=CategorySeeder --force )

log "8 cache config, routes, events and views"
( cd "$rel/api" && "$PHP" artisan config:cache && "$PHP" artisan route:cache && "$PHP" artisan event:cache && "$PHP" artisan view:cache )
# The owner credentials only ever live in MIGRATE_ENV_FILE: they must not have been baked into the cached config.
owner_user="$(sed -n 's/^DB_USERNAME=//p' "$MIGRATE_ENV_FILE" | head -1 | tr -d '\r"')"
if [ -n "$owner_user" ] && grep -qF "$owner_user" "$rel/api/bootstrap/cache/config.php"; then die "the cached config contains the owner role name: migration credentials leaked into the runtime config"; fi

log "9 portal:health (database, migrations, cache, storage)"
( cd "$rel/api" && "$PHP" artisan portal:health )

# The artisan steps above ran with umask 002 and created group-writable files (vendor, bootstrap/cache): lock the tree again.
chmod -R g-w,o-rwx "$rel"

log "10 switch current -> $id"
prev="$(readlink "$ROOT/current" 2>/dev/null || true)"
# `previous` is what rollback.sh goes back to (never guessed from directory times).
[ -z "$prev" ] || { ln -sfn "$prev" "$ROOT/previous.tmp" && mv -Tf "$ROOT/previous.tmp" "$ROOT/previous"; }
ln -sfn "$rel" "$ROOT/current.tmp" && mv -Tf "$ROOT/current.tmp" "$ROOT/current"
ok=1   # from here on the new release is live: never delete it automatically

log "11 reload PHP-FPM"
$RELOAD || log "WARNING: the reload command failed: run it by hand, opcache may still serve the previous release"

log "12 queue:restart"
( cd "$rel/api" && "$PHP" artisan queue:restart ) || log "WARNING: queue:restart failed"

log "13 prune old releases (keeping $KEEP, never the current or the previous one)"
cur="$(cd "$ROOT/current" && pwd -P)"
prevp=""; [ -z "$prev" ] || prevp="$(cd "$prev" 2>/dev/null && pwd -P || true)"
# shellcheck disable=SC2012
ls -1dt "$ROOT"/releases/*/ 2>/dev/null | tail -n +"$((KEEP + 1))" | while read -r old; do
  p="$(cd "$old" && pwd -P)"
  [ "$p" = "$cur" ] || [ "$p" = "$prevp" ] || rm -rf "$p"
done

log "done. previous release: ${prev:-none}"
