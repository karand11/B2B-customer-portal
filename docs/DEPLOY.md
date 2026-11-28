# Deploying the portal (one Linux VPS)

Everything here is built and rehearsed locally in Phase 8 (`ops/server/rig`, see "Rehearsal"; the base image there is Debian-based PHP, the VPS is Ubuntu 24.04 with Nginx 1.24, and the Nginx file is written for 1.24). Nothing has run on a real
server yet: the steps marked **[first time]** are done once, by a person with root on the server.

Stack: Nginx (TLS, SPA, proxy to PHP-FPM over a socket) + PHP 8.3-FPM + PostgreSQL 16 + Supervisor (queue worker) + cron
(scheduler, nightly backup). No Docker on the server.

## 0. What you need to provide
| Item | Notes |
| --- | --- |
| A VPS (Ubuntu 24.04 LTS suggested, 2 vCPU / 4 GB, 40 GB disk) and a domain with an A/AAAA record | HTTPS is required: the app refuses to serve in production without it |
| A mail provider (SMTP) and DNS access for the sending domain | section 6 |
| Real invoice seller details, VAT rate, legal review of the invoice wording | section 9 |
| A security contact mailbox | replace the TODO in `docs/SECURITY.md` |

## 1. Server set-up [first time]
Packages: `nginx php8.3-fpm php8.3-cli php8.3-pgsql php8.3-mbstring php8.3-xml php8.3-curl php8.3-zip php8.3-gd php8.3-intl
postgresql-client supervisor certbot python3-certbot-nginx composer age unzip git` (PostgreSQL itself on this host or a
managed instance; `pg_trgm` is needed, so the migration role must be allowed `CREATE EXTENSION`: verify on managed Postgres in staging).

```bash
# users and directories. Group www-data (Nginx, PHP-FPM, the worker) must read every release and write storage and logs;
# the deploy user is a MEMBER of it, and the directories are setgid so new files inherit the group. umask is 002 everywhere.
useradd --system --create-home --shell /bin/bash -G www-data portal-deploy   # deploys, runs the nightly backup; may reload php-fpm
install -d -o portal-deploy -g www-data -m 2750 /srv/portal /srv/portal/releases
install -d -o portal-deploy -g www-data -m 2770 /srv/portal/shared /srv/portal/shared/storage
install -d -o www-data -g www-data -m 2770 /var/log/portal
install -d -o portal-deploy -g portal-deploy -m 750 /etc/portal
install -d -o portal-deploy -g portal-deploy -m 700 /srv/portal/incoming      # CI uploads release tarballs here, not to a shared /tmp
install -d -o portal-deploy -g portal-deploy -m 700 /var/backups/portal
sudo -u portal-deploy mkdir -p /srv/portal/shared/storage/{app/private/quotes,framework/{cache,sessions,views},logs,fonts}
chgrp -R www-data /srv/portal/shared/storage && chmod -R g+rwX /srv/portal/shared/storage && find /srv/portal/shared/storage -type d -exec chmod g+s {} +
echo 'portal-deploy ALL=(root) NOPASSWD: /usr/bin/systemctl reload php8.3-fpm' > /etc/sudoers.d/portal-deploy && chmod 440 /etc/sudoers.d/portal-deploy && visudo -c
# PHP-FPM must also create files group-writable: systemctl edit php8.3-fpm  ->  [Service]\nUMask=0002

# config from this repository (ops/server/)
cp ops/server/php/portal.ini        /etc/php/8.3/fpm/conf.d/90-portal.ini
cp ops/server/logrotate/portal      /etc/logrotate.d/portal
cp ops/server/php/fpm-pool.conf     /etc/php/8.3/fpm/pool.d/portal.conf && rm -f /etc/php/8.3/fpm/pool.d/www.conf
cp docs/ops/nginx-spa-headers.conf  /etc/nginx/snippets/spa-headers.conf
cp ops/server/nginx/portal.conf     /etc/nginx/sites-available/portal.conf   # replace portal.example.com (`grep -n portal.example.com`)
ln -s /etc/nginx/sites-available/portal.conf /etc/nginx/sites-enabled/ && rm -f /etc/nginx/sites-enabled/default
cp ops/server/supervisor/portal-worker.conf /etc/supervisor/conf.d/ && supervisorctl reread && supervisorctl update
cp ops/server/cron/portal /etc/cron.d/portal
certbot --nginx -d portal.example.com      # then `nginx -t && systemctl reload nginx`; renewal is automatic
```
Firewall: allow 22, 80, 443 only. Keep PostgreSQL on localhost (or the provider's private network).
The SPA header file starts WITHOUT HSTS and with an enforced CSP; see section 7 for the staged roll-out.

## 2. Database [first time]
Create the database and the two roles with `ops/db/roles.sql` (as the PostgreSQL superuser). `OWNER_PASSWORD` and `APP_PASSWORD`
come from the environment, never the command line:
```bash
createdb portal
OWNER_PASSWORD=... APP_PASSWORD=... psql -d portal -f ops/db/roles.sql
```
The app runs as `portal_app` (cannot TRUNCATE, ALTER or touch audit rows); migrations run as `portal_owner`. `roles.sql` is re-run by
every deploy (deploy step 7) because the audit-table revoke is lost when a migration recreates a table.
Files on the server (all mode 600, owner `portal-deploy`):
- `/etc/portal/migrate.env`: `DB_USERNAME=portal_owner`, `DB_PASSWORD=...` (the owner role, used only for `migrate`)
- `/etc/portal/roles.env`: `OWNER_PASSWORD`, `APP_PASSWORD`, `PGHOST`, `PGUSER` (a superuser or CREATEROLE role), `PGPASSWORD`, `PGDATABASE`
- `/etc/portal/backup.env`: see section 5 (mode 600, owner `portal-deploy`)

These env files are read as plain `KEY=VALUE` lines, never executed: write values as they are (a `$`, `&` or `;` in a password is fine; quotes around a value are optional).
- `/srv/portal/shared/.env`: the application environment (below)

## 3. Application environment [first time]
Copy `docs/ops/env.production.example` to `/srv/portal/shared/.env` (mode 640, owner `portal-deploy`, group `www-data`) and fill it in.
Specific to this layout: `TRUSTED_PROXIES_NONE=true` and an empty `TRUSTED_PROXIES` (Nginx talks to PHP over a socket, so there is no
proxy hop to trust), `TRUSTED_HOSTS=portal.example.com`, `SESSION_SECURE_COOKIE=true`, `APP_DEBUG=false`, `LOG_STACK=daily_json`, real
`INVOICING_*` and `MAIL_*`. Generate the key once: `php artisan key:generate --show` (keep a sealed copy elsewhere: losing it ends every session
and breaks queued encrypted jobs). Then, on the server, `php artisan portal:check-config` must exit 0 (it also runs inside every deploy).

`migrate:fresh`, `migrate:refresh`, `migrate:reset`, `migrate:rollback` and `db:wipe` refuse to run when `APP_ENV` is anything but `local`, `testing` or `loadtest`
(so also on staging); the deploy's forward `php artisan migrate --force` is not affected. To undo a migration, restore the pre-deploy backup (section 4).

Never run the demo seeders: `DatabaseSeeder` only runs `RolesSeeder` and `CategorySeeder` outside `local`/`testing`.

## 4. Deploy, rollback
### By hand (also what CI does)
```bash
# on a build machine: (cd web && npm ci && npm run build) && ops/deploy/package.sh release-<sha>.tar.gz   (same script CI uses)
# on the server, as portal-deploy:
MIGRATE_ENV_FILE=/etc/portal/migrate.env ROLES_ENV_FILE=/etc/portal/roles.env BACKUP_ENV_FILE=/etc/portal/backup.env \
  ops/deploy/deploy.sh /tmp/release-<sha>.tar.gz <sha>
ops/deploy/smoke.sh https://portal.example.com          # add SMOKE_EMAIL / SMOKE_PASSWORD for the signed-in checks
```
`deploy.sh` order: lock (one deploy at a time), unpack and give the release to group `www-data`, link shared `.env` and `storage`, `composer install --no-dev`,
`portal:check-config`, **pre-deploy backup**, migrate as the owner, re-run `roles.sql` and **verify the grants** (`ops/db/check-grants.sql`), seed roles and
categories (idempotent, never demo data), cache config/routes (and refuse if the owner credentials ended up in the cache), `portal:health`, **atomic switch of
`current`** (the old one is remembered as `previous`), reload PHP-FPM, `queue:restart`, prune old releases (5 kept). Any failure before the switch leaves the
running release untouched and removes the half-built one. After the FIRST deploy start the worker: `supervisorctl start portal-worker`.

### From CI
`.github/workflows/deploy.yml`: staging deploys after CI is green on `main`; production is a manual run (workflow dispatch) that waits for a
reviewer's approval. One-off set-up: repository variable `DEPLOY_ENABLED=true`; environments `staging` and `production` with secrets
`DEPLOY_SSH_KEY`, `DEPLOY_KNOWN_HOSTS` (output of `ssh-keyscan -t ed25519 <host>`, verified out of band), optional `SMOKE_EMAIL`/`SMOKE_PASSWORD`
(a CUSTOMER smoke account), and variables `DEPLOY_HOST`, `DEPLOY_USER`, `SMOKE_URL`. The deploy user's key must be limited to that user; restrict it in `authorized_keys` (`restrict,from="<GitHub runner ranges or your bastion>" ssh-ed25519 ...`) where you can.
**Set each environment's "Deployment branches" to `main` only** (Settings, Environments): the workflow also refuses a commit that is not on `main` or has no green CI run of a push to `main`, but the branch rule keeps a modified copy of the workflow from reading the environment's secrets.
A failed smoke test rolls the code back automatically.

### Rollback
`ops/deploy/rollback.sh` switches `current` back to the release recorded as `previous` (rebuilding its config cache from the CURRENT `.env`), reloads PHP-FPM and restarts the workers (seconds). Run twice, it switches forward again.
**Migrations are forward-only and are NOT undone.** Write migrations so the previous release still runs on the new schema (add, never rename
or drop in the same release). If a migration is the problem: stop the app (`rollback.sh` first, or maintenance page), restore the step-5
backup into a new database (`docs/ops/backup.md`), re-apply `roles.sql`, point `.env` at it, check, switch.

### Announce
The first deploy of the Phase 7 code ends every existing session (older sessions carry no epoch): tell users to sign in again.

## 5. Backups
`ops/backup/nightly.sh` (cron, 02:30) writes an **age-encrypted** set to `OUT_DIR` (database dump, quote files, checksum), prunes sets older
than `RETENTION_DAYS` (14) and can copy off the host (`OFFSITE_CMD`). `/etc/portal/backup.env`:
```
PGHOST=127.0.0.1
PGUSER=portal_app          # the runtime role can read every table; the owner password stays in migrate.env only
PGPASSWORD=...
PGDATABASE=portal
OUT_DIR=/var/backups/portal
STORAGE_DIR=/srv/portal/shared/storage/app/private/quotes
BACKUP_AGE_RECIPIENT=age1...      # PUBLIC key; keep the private key off this server (password manager + a sealed copy)
RETENTION_DAYS=14
OFFSITE_CMD=rclone copy "$BACKUP_DIR" remote:portal/$(basename "$BACKUP_DIR")
```
(The file is data, not a script: write `OFFSITE_CMD` exactly like this, no extra quoting. Make the off-site store write-only for this server, so that a compromised server cannot replace old sets.)
A backup that lives only on the same disk is not a backup: configure `OFFSITE_CMD` before go-live. **Test the restore** (`docs/ops/backup.md`,
`ops/backup/restore-drill.sh` from a decrypted set) before launch and then quarterly; log it in `docs/ops/restore-log.md`.

## 6. Mail
Use any SMTP provider (`MAIL_*` in `.env`). On the sending domain publish: **SPF** (`v=spf1 include:<provider> -all`), the provider's **DKIM**
records, and **DMARC** (`_dmarc` TXT, start with `v=DMARC1; p=none; rua=mailto:<mailbox>`, move to `quarantine` after two clean weeks). Verify with a
real message to a Gmail and an Outlook mailbox (headers must show `spf=pass dkim=pass dmarc=pass`). `QUOTES_NOTIFY_ADDRESS` must be a monitored shared
mailbox. The worker (Supervisor `portal-worker`) sends the mail: `supervisorctl status portal-worker` must be RUNNING; the daily scheduler heartbeat
shows in `php artisan portal:health --strict`.

## 7. HTTPS, headers, CSP, HSTS roll-out
1. Staging first. Keep the CSP as `Content-Security-Policy-Report-Only` in `/etc/nginx/snippets/spa-headers.conf` for the first staging pass. Click through login,
   catalog, a quote with an attachment, an order and an invoice PDF in a browser with the DevTools console open: no CSP messages. Then rename the header to
   `Content-Security-Policy` and repeat once.
2. HSTS ramp (one source: Laravel on `/api`; the SPA snippet has it commented out): `PORTAL_HSTS_MAX_AGE=300` for the first day, `86400` for a week, then `31536000`.
   No `includeSubDomains`, no `preload`. Run `SMOKE_EXPECT_HSTS=1 ops/deploy/smoke.sh ...` once it is on.
3. Verify: `ops/deploy/smoke.sh`, plus `curl -sI https://portal.example.com/ | grep -i -E 'content-security|strict-transport|x-frame'`.

## 8. Operating
- Logs: `/srv/portal/shared/storage/logs/` (structured JSON, request id in every line; the SPA shows "Reference: <id>" on error screens),
  `/var/log/portal/{php-error,worker,scheduler,backup,health}.log` (rotated weekly). `health.log` gets a block only when the 5-minute `portal:health --strict` fails. Treat them as sensitive. Alert on level `error` (for example a monitoring agent or a
  cron `grep` that mails you) and on `https://portal.example.com/api/v1/health/ready` from an external uptime monitor.
- First admin [first time]: `cd /srv/portal/current/api && php artisan portal:create-admin <email> "<name>" --generate` (the password is printed once on the screen: store it in the password manager. There is no
  change-password screen in v1: the admin uses "Forgot password" once mail works to set one they choose). The command refuses when an admin already exists unless `--force`.
  Everyone else is invited from the admin UI. With a real terminal you can omit `--generate` and type the password twice instead.
- Queue stuck: `supervisorctl restart portal-worker`; failed jobs: `php artisan queue:failed`.
- Disk: the daily `quotes:storage-check` warns on low disk, orphan files and companies near their upload cap.

## 9. Launch checklist
- [ ] `APP_ENV=production`, `APP_DEBUG=false`, `portal:check-config` exits 0 (use `--strict`: it also fails on a placeholder invoice seller)
- [ ] Real `INVOICING_*` seller details and VAT rate; the invoice wording, VAT and numbering reviewed by someone qualified (legal sign-off)
- [ ] Real catalog imported through the admin import (preview, then apply); a few products checked by hand
- [ ] `QUOTES_NOTIFY_ADDRESS` is a monitored mailbox; SPF/DKIM/DMARC pass; invitation and password-reset mails arrive
- [ ] Backup ran, an encrypted set exists off the host, restore drill done on a fresh database and the app ran against it
- [ ] CSP enforced, HSTS on, HTTP redirects to HTTPS, cookies Secure, no stack traces (`ops/deploy/smoke.sh`)
- [ ] First admin created; sample customer company and user invited from the UI
- [ ] Security contact in `docs/SECURITY.md`; alerting and external uptime monitor in place
- [ ] User guides handed out (`docs/guides/customer.md`, `docs/guides/staff.md`)
- [ ] UAT: 2-3 real users each complete one task (place an order, request and accept a quote, download an invoice); feedback logged in `docs/phase-8-uat.md`
- [ ] Rollback rehearsed on staging

## Rehearsal (what was proven without a server)
`ops/server/rig/` builds a Debian container with the real Nginx, PHP-FPM and Supervisor configs, a self-signed certificate and `APP_ENV=staging`, runs
`deploy.sh` twice, a failing deploy (the running release must keep serving), `rollback.sh` and `smoke.sh`. Results: `docs/phase-8-results.md`.
