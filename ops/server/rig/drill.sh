#!/usr/bin/env bash
# Staging rehearsal (Phase 8): proves docs/DEPLOY.md end to end on a throwaway container, no real server needed.
#
#   bash ops/server/rig/drill.sh            (needs Docker; builds the SPA first unless web/dist exists and SKIP_WEB_BUILD=1)
#
# What it does, in order (every step must pass or the drill stops with a non-zero exit):
#   1 build the SPA, package a release exactly like .github/workflows/deploy.yml
#   2 start the rig: Nginx (self-signed TLS) + PHP-FPM + Supervisor + Postgres 16; create the DB roles with ops/db/roles.sql
#   3 deploy release A (pre-deploy backup is age-encrypted), smoke test: HTTPS, headers, no stack traces
#   4 create a customer + the first admin (portal:create-admin when present), signed-in smoke test incl. quote write
#   5 deploy release B (the app serves B, A is kept)
#   6 FAILING deploy C (a migration that throws): the running release must keep serving and no half-built release may remain
#   7 rollback to A, smoke test again
#   8 restore the encrypted backup into a fresh database and boot the app against it
# Everything runs inside the containers; nothing listens on the host. Throwaway passwords are generated per run.
set -euo pipefail
# Git Bash on Windows rewrites arguments that look like Linux paths (/usr/local/...) before docker sees them.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"
COMPOSE=(docker compose -f ops/server/rig/compose.yml)
dc() { "${COMPOSE[@]}" "$@"; }
sx() { dc exec -T server "$@"; }                 # as root
sd() { dc exec -T -u portal-deploy server "$@"; }  # as the deploy user
say() { echo; echo "=== $*"; }
fail() { echo "DRILL FAILED: $*" >&2; exit 1; }
work="$(mktemp -d)"
cleanup() { [ "${KEEP_RIG:-0}" = "1" ] || dc down -v --remove-orphans >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

owner_pw="$(openssl rand -hex 12)"; app_pw="$(openssl rand -hex 12)"; smoke_pw="$(openssl rand -hex 12)Aa1!"; admin_pw=""
SUPER="rig-superuser-pw"

say "1 build and package"
if [ "${SKIP_WEB_BUILD:-0}" != "1" ] || [ ! -f web/dist/index.html ]; then ( cd web && npm run build >/dev/null ); fi
bash ops/deploy/package.sh "$work/A.tar.gz" >/dev/null
mkdir -p "$work/bad"; cat > "$work/bad/2099_01_01_000000_fail_on_purpose.php" <<'PHP'
<?php
use Illuminate\Database\Migrations\Migration;
return new class extends Migration { public function up(): void { throw new RuntimeException('deliberate failure (drill step 6)'); } };
PHP
PACKAGE_EXTRA_MIGRATIONS="$work/bad" bash ops/deploy/package.sh "$work/C.tar.gz" >/dev/null
# B differs from A by one harmless file so it is a real second release
PACKAGE_MARKER="release B" bash ops/deploy/package.sh "$work/B.tar.gz" >/dev/null

say "2 start the rig"
dc up -d --build --wait db
dc up -d --build server
sleep 3
sx env OWNER_PASSWORD="$owner_pw" APP_PASSWORD="$app_pw" PGPASSWORD="$SUPER" psql -X -q -h db -U postgres -d portal -v ON_ERROR_STOP=1 -f - < ops/db/roles.sql >/dev/null
echo "roles created"
age_out="$(sx sh -c 'age-keygen 2>/dev/null')"; age_pub="$(printf '%s\n' "$age_out" | sed -n 's/^# public key: //p')"
[ -n "$age_pub" ] || fail "could not generate an age key"
printf '%s\n' "$age_out" | grep '^AGE-SECRET-KEY' > "$work/age.key"

appkey="base64:$(openssl rand -base64 32)"
sx sh -c "cat > /srv/portal/shared/.env && chown portal-deploy:www-data /srv/portal/shared/.env && chmod 640 /srv/portal/shared/.env" <<EOF
APP_NAME=Portal
APP_ENV=staging
APP_DEBUG=false
APP_KEY=$appkey
APP_URL=https://portal.rig.test
APP_URL_WEB=https://portal.rig.test
CORS_ALLOWED_ORIGINS=https://portal.rig.test
SANCTUM_STATEFUL_DOMAINS=portal.rig.test
TRUSTED_HOSTS=portal.rig.test
TRUSTED_PROXIES=
TRUSTED_PROXIES_NONE=true
PORTAL_HSTS_MAX_AGE=31536000
SESSION_DRIVER=database
SESSION_LIFETIME=120
SESSION_SECURE_COOKIE=true
SESSION_SAME_SITE=lax
SESSION_HTTP_ONLY=true
SESSION_COOKIE=__Host-portal_session
SESSION_ENCRYPT=true
CACHE_STORE=database
QUEUE_CONNECTION=database
DB_CONNECTION=pgsql
DB_HOST=db
DB_PORT=5432
DB_DATABASE=portal
DB_USERNAME=portal_app
DB_PASSWORD=$app_pw
MAIL_MAILER=smtp
MAIL_HOST=127.0.0.1
MAIL_PORT=2525
MAIL_FROM_ADDRESS=portal@localhost
QUOTES_NOTIFY_ADDRESS=quotes@localhost
INVOICING_SELLER_NAME="Rehearsal Seller Ltd"
INVOICING_SELLER_ADDRESS="1 Test Street|00000 Test City|Testland"
INVOICING_SELLER_TAX_ID="TEST-VAT-1"
INVOICING_SELLER_EMAIL=billing@localhost
INVOICING_SELLER_PHONE="+00 0000"
INVOICING_BANK_HOLDER="Rehearsal Seller Ltd"
INVOICING_BANK_NAME="Test Bank"
INVOICING_BANK_IBAN="XX00 TEST"
INVOICING_BANK_BIC=TESTBIC
INVOICING_VAT_RATE_BP=2000
LOG_CHANNEL=stack
LOG_STACK=daily_json
LOG_LEVEL=warning
AUTH_PASSWORD_BREACH_CHECK=false
EOF
sx sh -c "umask 077; printf 'DB_USERNAME=portal_owner\nDB_PASSWORD=$owner_pw\n' > /etc/portal/migrate.env; \
  printf 'OWNER_PASSWORD=$owner_pw\nAPP_PASSWORD=$app_pw\nPGHOST=db\nPGUSER=postgres\nPGPASSWORD=$SUPER\nPGDATABASE=portal\n' > /etc/portal/roles.env; \
  printf 'PGHOST=db\nPGUSER=portal_app\nPGPASSWORD=$app_pw\nPGDATABASE=portal\nOUT_DIR=/var/backups/portal\nSTORAGE_DIR=/srv/portal/shared/storage/app/private/quotes\nBACKUP_AGE_RECIPIENT=$age_pub\nRETENTION_DAYS=14\n' > /etc/portal/backup.env; \
  chown portal-deploy:portal-deploy /etc/portal/*.env; install -d -o portal-deploy -m 700 /var/backups/portal /var/backups/offsite"
# OFFSITE_CMD with quotes and $(...) in it: the env files are read as data, never executed (security review M2)
sx sh -c "cat >> /etc/portal/backup.env" <<'EOF'
OFFSITE_CMD=cp -r "$BACKUP_DIR" "/var/backups/offsite/$(basename "$BACKUP_DIR")"
EOF
sx nginx -t 2>&1 | tail -3; sx nginx -t >/dev/null 2>&1 || fail "nginx -t failed"
sx /usr/local/sbin/php-fpm -t 2>&1 | tail -1

hostpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi; }   # docker.exe needs Windows paths under Git Bash
put() { dc cp "$(hostpath "$work")/$1.tar.gz" "server:/tmp/release-$2.tar.gz"; sx chmod 644 "/tmp/release-$2.tar.gz"; }
deploy() { # deploy <tarball-id> <release-id>
  put "$1" "$2"
  sd sh -c "d=\$(mktemp -d); tar -xzf /tmp/release-$2.tar.gz -C \$d ops; \
    PORTAL_ROOT=/srv/portal RELOAD_CMD='sudo /usr/local/bin/portal-reload' MIGRATE_ENV_FILE=/etc/portal/migrate.env ROLES_ENV_FILE=/etc/portal/roles.env BACKUP_ENV_FILE=/etc/portal/backup.env \
    bash \$d/ops/deploy/deploy.sh /tmp/release-$2.tar.gz $2; rc=\$?; rm -rf \$d; exit \$rc"
}
smoke() { sx sh -c "SMOKE_CACERT=/etc/letsencrypt/live/portal.rig.test/fullchain.pem SMOKE_EXPECT_HSTS=1 SMOKE_HTTP_URL=http://portal.rig.test ${*:2} bash /srv/portal/current/ops/deploy/smoke.sh https://portal.rig.test"; }
current() { sx sh -c 'basename "$(readlink -f /srv/portal/current)"'; }

say "3 deploy release A and smoke test"
deploy A rel-a
[ "$(current)" = "rel-a" ] || fail "current is not rel-a"
smoke x
# the worker gave up (FATAL) before the first release existed: `start` it now, exactly as docs/DEPLOY.md says after the first deploy
sx supervisorctl -c /etc/supervisor/supervisord.conf start portal-worker || true; sleep 3
sx supervisorctl -c /etc/supervisor/supervisord.conf status portal-worker | grep -q RUNNING || fail "the queue worker is not running"
# the code tree must be READ-only for www-data (security review H2), and an offsite copy must exist
sx su -s /bin/sh www-data -c "test -r /srv/portal/current/ops/backup/nightly.sh && ! test -w /srv/portal/current/ops && ! test -w /srv/portal/current/api/vendor && ! test -w /srv/portal/current/api/bootstrap/cache/config.php" || fail "www-data can write the release tree"
echo "release tree is read-only for www-data"
sx sh -c "ls /var/backups/offsite/*/*.age >/dev/null" || fail "the OFFSITE_CMD copy was not made"
echo "offsite copy made (OFFSITE_CMD parsed as data)"
# reset/invitation tokens must never reach the Nginx access log (security review M3)
sx sh -c "curl -s --cacert /etc/letsencrypt/live/portal.rig.test/fullchain.pem -o /dev/null \"https://portal.rig.test/reset-password?token=SECRETTOKEN123&email=a@b.test\"; sleep 1; ! grep -q SECRETTOKEN123 /var/log/nginx/portal.access.log && grep -q reset-password /var/log/nginx/portal.access.log" || fail "a token reached the access log"
echo "access log carries no query string"
echo "backup sets (must be encrypted):"; sx sh -c 'ls /var/backups/portal/*/ | head; ! ls /var/backups/portal/*/*.dump 2>/dev/null' || fail "a plaintext dump was left behind"

say "4 customer and first admin, signed-in smoke test"
sd sh -c "cd /srv/portal/current/api && php -r '
require \"vendor/autoload.php\";
\$app = require \"bootstrap/app.php\";
\$app->make(Illuminate\\Contracts\\Console\\Kernel::class)->bootstrap();
\$c = (new App\\Models\\Company)->forceFill([\"name\" => \"Rehearsal Co\"]); \$c->save();
App\\Models\\User::provision(\"customer\", \"smoke@rehearsal.test\", [\"name\" => \"Smoke Customer\", \"password\" => \"$smoke_pw\", \"email_verified_at\" => now()], \$c);
echo \"customer created\\n\";'"
if sx sh -c 'cd /srv/portal/current/api && php artisan list --raw | grep -q "^portal:create-admin"'; then
  out="$(sd sh -c 'cd /srv/portal/current/api && php artisan portal:create-admin first.admin@rehearsal.test "First Admin" --generate --no-interaction')"
  admin_pw="$(printf '%s\n' "$out" | sed -n 's/.*[Pp]assword[^:]*: *//p' | tail -1)"
  echo "first admin created (password length ${#admin_pw})"
  out2="$(sd sh -c 'cd /srv/portal/current/api && php artisan portal:create-admin second.admin@rehearsal.test "Second" --generate --no-interaction; echo rc=$?' || true)"
  printf '%s' "$out2" | grep -q "rc=1" || fail "a second admin must be refused without --force"
  echo "second admin refused without --force (ok)"
else
  echo "portal:create-admin is not in this release yet: skipped"
fi
smoke x "SMOKE_EMAIL=smoke@rehearsal.test SMOKE_PASSWORD='$smoke_pw' SMOKE_WRITE=1"

say "5 deploy release B"
deploy B rel-b
[ "$(current)" = "rel-b" ] || fail "current is not rel-b"
sx sh -c 'ls /srv/portal/releases' | tr '\n' ' '; echo
smoke x "SMOKE_EMAIL=smoke@rehearsal.test SMOKE_PASSWORD='$smoke_pw'"

say "6 a failing deploy must leave release B serving"
if deploy C rel-c; then fail "the deploy with a failing migration was expected to fail"; fi
[ "$(current)" = "rel-b" ] || fail "current moved to $(current) after a failed deploy"
sx sh -c 'test ! -e /srv/portal/releases/rel-c' || fail "the half-built release rel-c was not removed"
smoke x
echo "failed deploy left rel-b serving and cleaned up rel-c"

say "7 rollback"
sd sh -c "PORTAL_ROOT=/srv/portal RELOAD_CMD='sudo /usr/local/bin/portal-reload' bash /srv/portal/current/ops/deploy/rollback.sh"
[ "$(current)" = "rel-a" ] || fail "rollback did not switch to rel-a"
smoke x "SMOKE_EMAIL=smoke@rehearsal.test SMOKE_PASSWORD='$smoke_pw'"

say "8 restore the encrypted backup into a fresh database"
set_dir="$(sx sh -c 'ls -1d /var/backups/portal/20* | tail -1')"
dc cp "$(hostpath "$work")/age.key" server:/tmp/age.key
sx sh -c "set -e; d=\$(mktemp -d); cd \$d; ts=\$(basename $set_dir); \
  age -d -i /tmp/age.key -o \$ts.dump $set_dir/\$ts.dump.age; age -d -i /tmp/age.key -o \$ts-files.tar.gz $set_dir/\$ts-files.tar.gz.age; cp $set_dir/\$ts.sha256 .; \
  PGHOST=db PGUSER=postgres PGPASSWORD=$SUPER bash /srv/portal/current/ops/backup/restore.sh \$d/\$ts.dump portal_restored >/dev/null; \
  PGPASSWORD=$SUPER psql -X -At -h db -U postgres -d portal_restored -c 'select count(*) from migrations' | grep -E '^[0-9]+\$'; rm -rf \$d /tmp/age.key"
echo "decrypted, checksum verified, restored into portal_restored"

echo; echo "RIG DRILL OK"
