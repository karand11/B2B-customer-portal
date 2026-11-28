#!/usr/bin/env bash
# Roll the CODE back to the previous release (Phase 8). Run as the deploy user, on the server:
#
#   ops/deploy/rollback.sh [release-id]     (default: the release before `current`)
#
# Switches `current` atomically, reloads PHP-FPM and restarts the queue workers. It does NOT undo migrations (they are
# forward-only). If the failed release changed the schema in a way the old code cannot run on, restore the pre-deploy
# backup instead (docs/DEPLOY.md, "Rollback"). Environment: PORTAL_ROOT, RELOAD_CMD, PHP_BIN as in deploy.sh.
set -euo pipefail

ROOT="${PORTAL_ROOT:-/srv/portal}"
PHP="${PHP_BIN:-php}"
RELOAD="${RELOAD_CMD:-sudo systemctl reload php8.3-fpm}"
die() { echo "[rollback] ERROR: $*" >&2; exit 1; }

cur="$(cd "$ROOT/current" 2>/dev/null && pwd -P)" || die "no current release at $ROOT/current"
umask 002
exec 9>"$ROOT/shared/deploy.lock"
flock -n 9 || die "a deploy or another rollback is running"
if [ -n "${1:-}" ]; then
  case "$1" in *[!a-zA-Z0-9._-]*|"") die "bad release id" ;; esac
  target="$ROOT/releases/$1"
else
  # deploy.sh records the release it replaced as `previous`; rolling back twice toggles, which is what an operator expects.
  [ -L "$ROOT/previous" ] || die "there is no previous release recorded ($ROOT/previous)"
  target="$(readlink "$ROOT/previous")"
fi
[ -d "$target" ] || die "no such release: $target"
target="$(cd "$target" && pwd -P)"
[ "$target" != "$cur" ] || die "$target is already the current release"

echo "[rollback] $cur -> $target"
# Rebuild the target's caches from the CURRENT shared .env (a secret rotated since that release was built must not come back).
( cd "$target/api" && "$PHP" artisan config:cache && "$PHP" artisan route:cache ) || die "could not rebuild the caches for $target: nothing was switched"
ln -sfn "$cur" "$ROOT/previous.tmp" && mv -Tf "$ROOT/previous.tmp" "$ROOT/previous"
ln -sfn "$target" "$ROOT/current.tmp" && mv -Tf "$ROOT/current.tmp" "$ROOT/current"
$RELOAD || echo "[rollback] WARNING: reload failed: run it by hand" >&2
( cd "$target/api" && "$PHP" artisan queue:restart ) || echo "[rollback] WARNING: queue:restart failed" >&2
echo "[rollback] done. Check: ops/deploy/smoke.sh https://<your-host>"
