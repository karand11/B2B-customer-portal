# Phase 8 design: Deployment and go-live (PREPARE-ONLY)

Branch `phase-8-deployment`. Inputs: the approved plan, `CLAUDE.md`, `docs/PLAN.md` (Phase 8), `docs/phase-7-design.md` (1.2 deployment items D01-D12, 3.1-3.3, 4.5, 5.3, 15), `docs/ops/*`, `ops/loadtest/*`, `ops/backup/*`, `ops/db/roles.sql`, `api/routes/console.php`. No HTTP endpoint and no table changes: `docs/api-contract.md` is unchanged (the audit action `user.admin_created` is already in its audit vocabulary table).

Scope rule: nothing here needs a real server, domain or mail provider. Everything is built and proven in a local Docker rig; items that need real infrastructure stay OPEN (section 7). No new PHP or npm dependency. New OS packages on the server (`age`, `supervisor`, `certbot`) and new CI tools (`actionlint` image, rig images) are not project dependencies but ARE new tools: listed in section 9 for approval.

State of the tree when this was written: `ops/deploy/{deploy,rollback,smoke}.sh`, `ops/server/{nginx,php,supervisor,cron}`, `docs/DEPLOY.md`, `api/app/Console/Commands/CreateAdmin.php` and `CreateAdminTest.php` already exist. This document is the spec they are reviewed and tested against. Where an existing file differs from the spec, it is listed as a gap G1..G22 in section 6 (fix before QA).

## 1. Decisions

| # | Topic | Decision |
| --- | --- | --- |
| A1 | Host layout | One Ubuntu 24.04 VPS. `/srv/portal/{releases/<id>,shared,current}`. `shared/` holds `.env` and `storage/` (logs, private quote files, fonts, framework cache). Each release links `api/.env` and `api/storage` into `shared/`. Nginx root `/srv/portal/current/web` (built SPA), PHP front controller `current/api/public/index.php` through `$realpath_root` (opcache keys files by release, so a switch never serves stale code). |
| A2 | Users and files | `portal-deploy`: SSH target of CI, owns releases, runs deploy, rollback, nightly backup; member of group `www-data`. `www-data`: PHP-FPM pool, queue worker, scheduler cron, Nginx workers. Code is NOT writable by `www-data` (a PHP compromise cannot rewrite code). Writable by both: `shared/storage`, `/var/log/portal`. Rule that makes this work (G3, G4): directories are setgid group `www-data`, and every writer runs with umask 002 (deploy artisan steps, PHP-FPM via systemd `UMask=0002` drop-in, Supervisor `umask=002`, scheduler cron). Secrets: `shared/.env` 0640 `portal-deploy:www-data`; `/etc/portal/{migrate,roles,backup}.env` 0600 `portal-deploy` (not readable by `www-data`, so the web process never sees the owner or superuser credentials). |
| A3 | Release model | Release id = UTC timestamp or short SHA. Tarball = `api/` (no vendor), `web/` (contents of `web/dist`), `ops/`. The deploy logic that runs is the one INSIDE the new tarball. `current` and `previous` are symlinks switched atomically (`ln -sfn` + `mv -T`); `deploy.sh` records the old target in `previous` (G7). Last 5 releases kept, never `current` or `previous`. One deploy at a time (`flock` on `shared/deploy.lock`, G8). |
| A4 | Migrations | Forward-only, run as `portal_owner` (credentials only in `/etc/portal/migrate.env`). Rule for every migration from now on: the PREVIOUS release must still run on the new schema (add, never rename or drop in the same release; drop in a later release). This is what makes a code-only rollback safe. |
| A5 | Rollback | `rollback.sh` = code only: flip `current` to `previous`, re-cache config for that release (G9), reload FPM, `queue:restart`. It CANNOT undo: migrations, data changes, sent emails, issued invoice numbers, a changed `.env`. A bad migration or data damage is repaired by restoring the pre-deploy backup into a NEW database (`docs/ops/backup.md`: `restore.sh`, `roles.sql`, truncate `sessions`, compare `invoice_number_counters`, switch `DB_DATABASE`). |
| A6 | Pre-deploy backup | Every deploy except the very first (no database yet) takes an encrypted backup before migrating; failure aborts. Implemented as `nightly.sh` with `NIGHTLY_NO_PRUNE=1` (already called that way by `deploy.sh` step 5). `SKIP_BACKUP=1` is refused when `APP_ENV` is production. |
| A7 | Deploy order | 1 lock, 2 unpack and permissions, 3 link shared, 4 `composer install --no-dev`, 5 `portal:check-config` (add `--strict` when APP_ENV is production), 6 pre-deploy backup, 7 migrate as owner (subshell, env from `migrate.env`), 8 re-run `roles.sql` AND verify grants (G5), 9 seed `RolesSeeder` then `CategorySeeder` explicitly (G6), 10 `config:cache route:cache event:cache view:cache` in a clean environment, then assert the owner role name is not in `bootstrap/cache/config.php` (G10), 11 `portal:health` (plain, not `--strict`), 12 switch `current`, 13 reload FPM, 14 `queue:restart`, 15 prune. Any failure before 12 leaves the running release serving and removes the half-built directory. After 12 the release is never deleted automatically. |
| A8 | Roles step | `roles.sql` needs a superuser (or CREATEROLE plus database ownership). Accepted for v1 on a single VPS: its credentials sit in `/etc/portal/roles.env` readable by `portal-deploy`. Residual risk R1: whoever controls the CI deploy key reaches DB superuser. Hardening (not built): root-owned wrapper invoked through one sudoers line that runs a root-owned copy of `roles.sql`. |
| A9 | Sessions | Ordinary deploys KEEP sessions (`SESSION_DRIVER=database`; `session_epoch` unchanged). Sessions END when: the first Phase 7 build goes live over older sessions (no stored epoch, fail-closed), `SESSION_COOKIE`/`SESSION_DRIVER`/`SESSION_ENCRYPT` change, `APP_KEY` changes, or a restore truncates `sessions`. `APP_KEY` change also breaks queued encrypted jobs. `DEPLOY.md` announces this for go-live (D10). |
| A10 | First admin | `php artisan portal:create-admin {email} {name} [--generate] [--force]` (section 2.2), already built and tested. Production uses the hidden prompt; `--generate` is for staging and rigs. |
| A11 | Seeding | Production and staging databases get `RolesSeeder` + `CategorySeeder` only. `deploy.sh` calls them by class, never plain `db:seed`. `DatabaseSeeder` additionally guards demo seeders to `local` and `testing` (existing). A Pest test pins both (section 3.1). `migrate:fresh`, `migrate:refresh`, `db:wipe` never appear in `ops/` (structure check, section 3.4). |
| A12 | Proxy trust | Nginx -> PHP-FPM over a unix socket: no proxy hop. Staging and production use `TRUSTED_PROXIES_NONE=true` with `TRUSTED_PROXIES` empty, `REMOTE_ADDR` is the client, and Nginx still OVERWRITES `HTTP_X_FORWARDED_FOR` with `$remote_addr`. If a CDN or load balancer is added later: list its IPs in `TRUSTED_PROXIES`, add Nginx `realip`, drop the flag. (`docs/ops/env.production.example` shows `TRUSTED_PROXIES=10.0.0.5`: DEPLOY.md section 3 already overrides it for this layout.) |
| A13 | HSTS | One source: Laravel (`PORTAL_HSTS_MAX_AGE`), sent on `/api` and `/sanctum` responses; the SPA snippet keeps it commented out. Browsers pin the whole host after the first HTTPS API response, which the SPA makes on load. Staged ramp in 2.9. |
| A14 | CSP | Enforced in the snippet by default. Staging first install uses the Report-Only variant (header name swapped, 2.9), enforced before launch. No report endpoint (Phase 7 Q20), so "report" means the browser console. |
| A15 | PHP-FPM | One pool, `pm=dynamic`, socket `/run/php/portal.sock`. No dedicated PDF pool: Phase 7 mixed load run (`docs/phase-7-results.md` section 3.2) shows PDF p95 about 0.5 s with catalog latency unaffected. |
| A16 | Deploy workflow | `.github/workflows/deploy.yml`, inert until `vars.DEPLOY_ENABLED == 'true'`. Secrets live in GitHub Environments and contain only SSH material and smoke accounts: no application secret (`.env`, `APP_KEY`, DB passwords) ever goes to GitHub. A failed smoke triggers `rollback.sh` automatically (matches DEPLOY.md) and leaves the job red. |
| A17 | Backups on the host | `nightly.sh` wraps `backup.sh`: age-encrypts, prunes, optional off-host command, refuses plaintext. Uses the `portal_app` role (SELECT everywhere is enough for `pg_dump`), so the owner password exists only in `migrate.env` (G12). |
| A18 | Alerting | No SDK, no new service (Phase 7 B1). Three signals: an EXTERNAL uptime monitor on `/api/v1/health/ready`; a 5-minute cron `portal:health --strict` whose failure writes a syslog line at `user.err` (heartbeat, failed jobs, migrations, storage); and log-based alerts on JSON lines with `level_name` ERROR or worse in `storage/logs/laravel-*.log`. Delivery channel is the operator's choice (Q3). |
| A19 | Rig base image | `ubuntu:24.04` (pinned by digest, filled in by hand like the other images), not Debian or `php:8.3-fpm`: same Nginx 1.24, PHP 8.3 packages, paths (`/etc/php/8.3/fpm`) and package list as DEPLOY.md section 1, so the config under test is the config that will run. Supervisor starts Nginx, FPM and the worker; `cron` runs the same `ops/server/cron/portal`. |
| A20 | Smoke from outside | `smoke.sh` runs against the public URL from the CI runner (real DNS and TLS path). In the rig it runs in the container against the network alias `portal.example.com` with `SMOKE_CACERT` pointing at the self-signed certificate (hostname and chain are really verified; `-k` is not used). |

## 2. Specifications

### 2.1 Server layout, deploy, rollback (files: `ops/deploy/*`, `ops/server/*`)

Files installed by hand once (root), see `docs/DEPLOY.md` sections 1-3: Nginx `portal.conf` and `spa-headers.conf`, PHP `90-portal.ini` and `portal.conf` pool, Supervisor `portal-worker.conf`, `/etc/cron.d/portal`, logrotate (G14). `deploy.sh` does not touch them; it only WARNS when an installed copy differs from the release copy (sha256 compare of the six files, no failure) so config drift is visible.

Environment contract of `deploy.sh <tarball> [id]` (existing, keep): `PORTAL_ROOT`, `PHP_BIN`, `COMPOSER_BIN`, `RELOAD_CMD`, `KEEP_RELEASES`, `SKIP_BACKUP`, `MIGRATE_ENV_FILE`, `ROLES_ENV_FILE`, `BACKUP_ENV_FILE`. Exit codes: 0 done, 1 failed, 2 usage. Output never contains a secret value; no `set -x`.

Grant verification (G5): `ops/db/check-grants.sql` (new, about 25 lines, psql with `ON_ERROR_STOP`, role names as variables like `roles.sql`) raises an exception unless, for the app role: no TRUNCATE/TRIGGER/REFERENCES on any `public` table, no UPDATE/DELETE on `audit_log` but SELECT and INSERT present, no CREATE on schema `public`, SELECT/INSERT/UPDATE/DELETE present on `orders`. Run by `deploy.sh` right after `roles.sql` with the same connection settings. `verify-roles.sh` stays the CI proof of `roles.sql` itself (scratch roles); `check-grants.sql` is the check on the real database.

`rollback.sh [id]`: default target is `previous`; refuses when the target equals `current` or lacks `api/vendor`; after switching it runs `config:cache route:cache` for the target in a clean environment (the target's baked config may hold secrets that were rotated), reloads FPM, `queue:restart`, prints "database NOT rolled back" and the smoke command. Running it twice flips back (documented).

### 2.2 `portal:create-admin` (as built, pinned by tests)

`php artisan portal:create-admin {email} {name} {--generate} {--force}` (`api/app/Console/Commands/CreateAdmin.php`).

| Aspect | Spec |
| --- | --- |
| Input | `email` trimmed and lower-cased, validated like `POST /admin/users` (email, max 255, unique case-insensitively). `name` 1-255, `InputRules::line()`. Role `admin`, no company, `email_verified_at` set, `active` true, created through `User::provision`. |
| Password | Never an argument or environment variable. Interactive: hidden prompt twice. `--generate`: 24 random alphanumeric characters, printed ONCE on stdout after "Administrator created.". Non-interactive without `--generate`: refuse (exit 1). Rules: `PasswordPolicy::rule()` (min 10, breach check when enabled). |
| Existing admin | Refuses (exit 1) when an ACTIVE, non-pending admin exists, unless `--force`. Inactive admins, pending invitations, staff and customers do not count. Check repeated inside the transaction under `pg_advisory_xact_lock(UserAdmin::ADMIN_SET_LOCK)`. An existing email is always refused (it never converts a customer into an admin). |
| Audit | One row in the SAME transaction: action `user.admin_created`, subject `user`, subject id = user id, label = email, actor none (`actor_role` `system`), `changes.after` = `name`, `role`, `company_id` (null), `active` (the redactor allowlist cannot carry a password). The row is visible in `GET /admin/audit-log` and accepted by its `action` filter. |
| Exit codes | 0 created. 1 for every refusal or failure (validation, duplicate, admin exists, no terminal, audit write failure rolls the user back). Messages never contain a password or token. |
| Hygiene | Arguments are email and name only, so shell history holds no secret. `--generate` output must be read from an interactive session: never in CI logs, never redirected to a file, scrollback cleared afterwards. Go-live uses the prompt, so nobody else ever sees the password; a lost password goes through the normal reset mail flow. No password reaches the application log (tested). |

### 2.3 Production seeding rule

`deploy.sh` runs `php artisan db:seed --force --class=RolesSeeder` then `--class=CategorySeeder` after `roles.sql` (both idempotent: `firstOrCreate`, `upsert` by slug). Without roles `portal:create-admin` cannot assign `admin`. Customers, companies, products, orders, invoices come only from the admin UI and the CSV import. No factories exist in a `--no-dev` install.

### 2.4 `ops/deploy/smoke.sh <base-url>`

Exit 0 only when every check passes. Reads the password only into a 0600 temp file used as the login body (never on a command line).

Read-only checks (always):
1. `GET /api/v1/health/ready` 200 and body `{"status":"ok"}`; `GET /api/v1/health` 200; `GET /up` 200.
2. With `SMOKE_HTTP_URL`: plain HTTP answers 301 or 308 to an `https://` Location.
3. SPA: `/` and `/login` 200; `Content-Security-Policy` or `-Report-Only` present; `nosniff`; `Referrer-Policy: origin`; `X-Frame-Options: DENY`; no `X-Powered-By`; `Server` header carries no version digits; `index.html` is `no-cache`; a hashed `/assets/*` file is `immutable`.
4. API: `GET /api/v1/me` 401 with `X-Request-Id`, `nosniff`, `Cache-Control: no-store`; unknown route 404 JSON without `vendor/`, `.php`, `Stack trace`, or a framework version; `/.env` and `/.git/config` not served; login without a CSRF token is 419, 422 or 401, never 500.
5. HSTS: when `SMOKE_EXPECT_HSTS=1`, `Strict-Transport-Security` present on an API response (default 0 so the ramp in 2.9 does not break the smoke) (G15).
6. `Host: evil.test` against the real address answers 000, 400, 421 or 444, never 200 (G16).
7. A 13 MB POST to `/api/v1/auth/login` answers 413, not 500 (G16).

Signed-in checks (`SMOKE_EMAIL`, `SMOKE_PASSWORD` of a CUSTOMER account): CSRF cookie 204; login 200/204; session cookie is `__Host-` prefixed, `Secure`, `HttpOnly`, `SameSite=Lax`, no `Domain`; `/me` 200; catalog search 200; orders, quotes, invoices lists 200; first invoice PDF is 200 and starts with `%PDF` (with `SMOKE_REQUIRE_PDF=1` a missing invoice FAILS instead of skipping); logout.

Writes (`SMOKE_WRITE=1`, staging only; the workflow never sets it for production): one quote request with note "SMOKE TEST - safe to delete"; with `SMOKE_ORDER=1` one cart item and one order. The smoke customer belongs to a dedicated company "Smoke Test Co". Once per environment staff issues an invoice for its first order so the PDF check is real (`SMOKE_REQUIRE_PDF=1` on staging). `SMOKE_INSECURE=1` stays for ad-hoc use; the rig uses `SMOKE_CACERT=<file>` (G15).

### 2.5 `ops/backup/nightly.sh`

Settings from `BACKUP_ENV_FILE` (default `/etc/portal/backup.env`): `PGHOST PGUSER PGPASSWORD PGDATABASE OUT_DIR STORAGE_DIR BACKUP_AGE_RECIPIENT RETENTION_DAYS OFFSITE_CMD`; optional `ALLOW_PLAINTEXT_BACKUP`, `NIGHTLY_NO_PRUNE`, `REQUIRE_OFFSITE`.

1. Runs `backup.sh` into a private temp directory under `OUT_DIR` (umask 077, so no plaintext set is visible outside it).
2. Encrypts `<ts>.dump` and `<ts>-files.tar.gz` with `age -r "$BACKUP_AGE_RECIPIENT"` (public key only; the private key is never on the server), writes `<ts>.dump.age`, `<ts>-files.tar.gz.age`, keeps the plaintext `<ts>.sha256` (hashes of the plaintext files, not secret), removes the plaintext files, then checks each `.age` is non-empty and starts with `age-encryption.org/v1`.
3. REFUSES to leave plaintext: no `BACKUP_AGE_RECIPIENT`, no `age` binary, or any encrypt failure means exit 2 and plaintext removed. `ALLOW_PLAINTEXT_BACKUP=1` keeps the plaintext set and prints a warning (rig test of the refusal only; never in production env files).
4. Prune (skipped with `NIGHTLY_NO_PRUNE=1`): delete sets older than `RETENTION_DAYS` (default 14) by file name timestamp, only files matching the exact `<ts>.*` patterns it wrote. The weekly and monthly tiers in `docs/ops/backup.md` stay a policy placeholder (Q2).
5. Off-host: if `OFFSITE_CMD` is set it is run once with the new files in `OUT_DIR`; a failure exits 3 but keeps the local set. When unset: a warning line, exit 0, unless `REQUIRE_OFFSITE=1`.
6. Exit codes: 0 ok, 1 backup failed, 2 refused (plaintext), 3 off-host copy failed. Logs to stdout (cron appends to `/var/log/portal/backup.log`); a non-zero exit also writes `logger -p user.err -t portal-backup`. Never prints the database password or recipient key material.
Restore path: decrypt with the private identity (`age -d -i key`), `sha256sum -c`, `restore.sh` into a NEW database (`docs/ops/backup.md`).

### 2.6 `.github/workflows/deploy.yml`

- Triggers: `workflow_dispatch` (inputs `environment` staging|production, `action` deploy|rollback) and `workflow_run` of `CI` completed. The `workflow_run` path runs only when `conclusion == 'success'`, `event == 'push'` and `head_branch == 'main'`, checks out `head_sha`, and targets staging only.
- Top-level `permissions: contents: read`; `concurrency: deploy-<environment>` with `cancel-in-progress: false`.
- Guard: every deploy job has `if: vars.DEPLOY_ENABLED == 'true'`; when it is not set the jobs are skipped (grey), not failed. When enabled, a first step fails fast with a clear message if a required secret is empty (the check tests `-n`, never prints values).
- Jobs: `build` (no environment, no secrets: checkout, Node 24, `npm ci`, `npm run build`, `ops/deploy/package.sh` -> `release.tar.gz` + `.sha256`, `upload-artifact`, 1 day); `staging` (environment `staging`); `production` (environment `production`: required reviewers, deployment branch restricted to `main`, `workflow_dispatch` only, never auto); each runs deploy, then smoke from the runner, then on smoke failure `rollback`.
- Environment secrets: `DEPLOY_SSH_KEY` (ed25519, used only for this), `DEPLOY_KNOWN_HOSTS` (verified out of band, never `ssh-keyscan` at run time), `SMOKE_EMAIL`, `SMOKE_PASSWORD`. Environment variables: `DEPLOY_HOST`, `DEPLOY_USER`, `SMOKE_URL`; repository variable `DEPLOY_ENABLED`.
- SSH: key written to a 0600 file, `StrictHostKeyChecking=yes`, `UserKnownHostsFile` = the pinned file, `IdentitiesOnly=yes`; key removed in an `always()` step. Server side the key is limited to `portal-deploy` with `restrict` (no forwarding, no pty); `portal-deploy` has sudo for exactly `systemctl reload php8.3-fpm`.
- Transfer: `scp` the tarball to a temp path on the server; over `ssh` extract only `ops/` from it into a temp directory and run that `ops/deploy/deploy.sh <tarball> <id>`, so the new release's own deploy logic runs (A3). Release id = `<UTC timestamp>-<short sha>`. Remove the temp files afterwards.
- Hygiene: every third-party action pinned by commit SHA with a version comment (same pins as `ci.yml`; new ones looked up by hand, none invented here); no `set -x`; secrets only in `env:` of the step that needs them; `actionlint` clean (job `ops-config`).
- Least privilege recap: the runner holds an SSH key and smoke credentials, nothing else. Compromise of the key = ability to run code as `portal-deploy` (R1); mitigations are environment approval, branch restriction and the `restrict` option.

### 2.7 CI job `ops-config` (added to `ci.yml`; runs on every push)

Builds the rig image (`ops/server/rig/Dockerfile`) and runs inside it, with the real files from `ops/server/` installed at their target paths and a throwaway self-signed certificate at the certbot paths:
1. `nginx -t` twice: enforcing snippet, and the Report-Only variant produced by the exact `sed` shown in DEPLOY.md section 7.
2. `php-fpm8.3 -tt` (full pool and ini parse).
3. Supervisor: `python3 -c "from supervisor.options import ServerOptions; ServerOptions().realize(['-c','<file>'])"` for `portal-worker.conf` (Supervisor has no dry-run flag; `realize` validates the file and exits non-zero on error).
4. `bash ops/server/validate.sh` (new): `bash -n` on every `ops/**/*.sh`; static assertions: `client_max_body_size 12m`, the snippet include appears in `/`, `/assets/`, `/index.html`, `server_tokens off`, `return 301 https://`, default-server `return 444`, no `ssl_protocols` below TLSv1.2, `fastcgi_param HTTP_X_FORWARDED_FOR $remote_addr`, PHP ini has `upload_max_filesize=11M`, `post_max_size=12M`, `memory_limit=256M`, `expose_php=0`, `validate_timestamps=0`, cron file has the `schedule:run` line and the nightly line, no script in `ops/` contains `migrate:fresh|migrate:refresh|db:wipe|set -x`, plain `db:seed` is absent from `ops/deploy`.
5. `actionlint` over `.github/workflows/*.yml` (pinned image digest filled in by hand).
The existing Vitest sync test (`security-headers.ts` vs `docs/ops/nginx-spa-headers.conf`) stays in the `web` job.

### 2.8 Alerting (docs only: `DEPLOY.md` section 8)

- Uptime: external monitor, HTTPS GET `/api/v1/health/ready` every minute, alert on non-200 or timeout (any free or paid service; provider-neutral).
- Host cron (add to `ops/server/cron/portal`, G13): `*/5 * * * * www-data cd /srv/portal/current/api && /usr/bin/php artisan portal:health --strict >/dev/null 2>&1 || logger -p user.err -t portal-health "portal:health failed"`. It fails on a missing or stale scheduler heartbeat, failed jobs, pending migrations, storage not writable.
- Error logs: `LOG_STACK=daily_json` writes `storage/logs/laravel-YYYY-MM-DD.log`, one JSON object per line. Alert rule: any line whose `level_name` is `ERROR`, `CRITICAL`, `ALERT` or `EMERGENCY`, rate at least 1 in 5 minutes. The alert text carries only `message`, `request_id` and the date (logs hold ids, never emails or bodies, but are still sensitive files). Delivery: a log shipper or monitoring agent, or `logger`-based syslog forwarding; choice is open (Q3). `QueueBusy` writes `Queue backlog` and failed jobs write `Queue job failed` (existing) and appear in the same stream.
- Test: the rig proves the signals EXIST (an ERROR line, a failed `portal:health`, a failed job line); wiring them to a channel is real-infra work.

### 2.9 CSP and HSTS rollout

CSP (Report-Only to enforce):
1. Staging install: `sed 's/^add_header Content-Security-Policy /add_header Content-Security-Policy-Report-Only /' docs/ops/nginx-spa-headers.conf > /etc/nginx/snippets/spa-headers.conf`, `nginx -t`, reload. (`frame-ancestors` is ignored in Report-Only; `X-Frame-Options: DENY` covers it.)
2. Walk a fixed click path in a real browser with DevTools open: login, catalog search, product page, add to cart, checkout, quote request with an upload, order history, invoice PDF download, admin pages as admin. Pass = zero CSP messages in the console. (`E2E_BASE_URL` does not exist in `e2e/playwright.config.ts`: DEPLOY.md mentions it, G17; either remove the mention or add it as a separate approved change.)
3. Install the enforcing snippet (plain copy), reload, repeat the click path and `smoke.sh`.
4. Production gets the enforcing snippet from day one only after step 3 passed on staging.

HSTS (one source: `PORTAL_HSTS_MAX_AGE` in `.env`, then `php artisan config:cache` through a deploy or `config:clear` + cache):
1. Start at `0` until HTTPS, redirect and cookies are verified by `smoke.sh`.
2. `300` (5 minutes). Verify with `curl -sI https://<host>/api/v1/health`. Run a day.
3. `86400` for a week. 4. `31536000` for launch. No `includeSubDomains`, no `preload`. Each step is an env change plus deploy; rollback of a bad HSTS is only possible within the already-sent max-age, hence the ramp.
Set `SMOKE_EXPECT_HSTS=1` once step 2 is reached.

### 2.10 Mail DNS (provider-neutral; `DEPLOY.md` section 6)

1. Choose the sending address `MAIL_FROM_ADDRESS` on a domain you control (a subdomain such as `mail.<domain>` keeps reputation separate); the visible From domain must equal the domain you authenticate (DMARC alignment).
2. SPF: exactly ONE TXT record on the sending domain, `v=spf1 include:<provider-spf> -all` (max 10 DNS lookups). 3. DKIM: publish the provider's selector records (CNAME or TXT) and wait until the provider shows "verified". 4. DMARC: TXT at `_dmarc.<domain>`: `v=DMARC1; p=none; rua=mailto:<monitored mailbox>`; after two weeks of clean aggregate reports `p=quarantine`, later `p=reject`.
5. Set `MAIL_*` and `QUOTES_NOTIFY_ADDRESS` in `/srv/portal/shared/.env`; deploy (config is cached). 6. Send a password-reset mail to a Gmail and an Outlook mailbox; "Show original" must read `spf=pass dkim=pass dmarc=pass`. 7. Check `supervisorctl status portal-worker` RUNNING and `queue:failed` empty. 8. Add a reverse DNS (PTR) request to the VPS provider if the mail is sent from the VPS itself (not needed for a relay provider).

## 3. Test plan per deliverable

### 3.1 Backend (backend-engineer, `api/`)

`portal:create-admin` is covered by `api/tests/Feature/Console/CreateAdminTest.php` (18 cases: prompt, API login, `--generate`, normalisation, duplicate, existing admin and `--force`, inactive and pending do not count, non-interactive refusal, validation, weak and breached password, one audit row, viewer and filter, no password in logs, rollback on audit failure, idempotent second run, no company). Add or confirm:
1. Production seeding pin (new `api/tests/Feature/Console/ProductionSeedingTest.php`): with the environment set to `production` and to `staging`, `db:seed` creates the three roles and the categories and leaves `users`, `companies`, `products`, `orders`, `quotes`, `invoices` empty; with `local` the demo seeders still run.
2. Running `RolesSeeder` and `CategorySeeder` twice changes nothing (idempotent), so `deploy.sh` can call them on every deploy.
3. `AuditLog::ACTIONS` contains `user.admin_created` (structure test).
4. A second case on `--force`: the new admin is created and the first is untouched.
5. `portal:check-config` still covers: `APP_DEBUG=true`, `SESSION_SECURE_COOKIE=false`, empty `TRUSTED_HOSTS`, empty `TRUSTED_PROXIES` without the flag, `LOG_LEVEL=debug`, placeholder seller (warning, failing under `--strict`) for `APP_ENV=staging` and `production` (existing `ProductionGuard` tests: re-run in the gate).

### 3.2 Frontend (frontend-engineer, `web/`)

No code change. Re-run: `security-headers.ts` vs `docs/ops/nginx-spa-headers.conf` sync test; existing `e2e/tests/headers.spec.ts`. Guides `docs/guides/customer.md` and `staff.md` are docs; QA reads them against the real UI once (every screen name and button label mentioned exists; "empty or tiny text files are not accepted" is stated).

### 3.3 Ops scripts (qa-engineer, in the rig, section 4)

| Deliverable | Cases |
| --- | --- |
| `deploy.sh` | happy path first deploy and second deploy; failing `check-config` (APP_DEBUG=true) stops at step 5, no backup, no migration, old release serving; failing migration (injected) stops at step 7 after the backup exists, `current` unchanged, half-built directory removed; failing `check-grants.sql` (revoke by hand) stops before the switch; missing `MIGRATE_ENV_FILE` refused; `SKIP_BACKUP` refused when APP_ENV=production; two concurrent deploys: second refuses; release id with `/` refused; owner role name absent from `bootstrap/cache/config.php`; seeds ran; file permissions (A2) allow both users to write logs and `www-data` to read the release; prune keeps 5 plus `previous`; a second deploy keeps existing sessions. |
| `rollback.sh` | back to previous, smoke green; again flips forward; refuses without previous; refuses a target equal to `current`; config re-cached; says database not rolled back. |
| `smoke.sh` | green on a healthy rig; each check can fail: stop DB (ready 503 and 500s), remove HTTPS redirect, Host not rejected, wrong cookie flags (set `SESSION_SECURE_COOKIE` false in a throwaway env), missing invoice with `SMOKE_REQUIRE_PDF=1`; `SMOKE_WRITE` creates exactly one quote (and one order with `SMOKE_ORDER=1`); password never in output or `ps`. |
| `nightly.sh` | encrypted outputs only, no plaintext left; refuses without recipient and without `age` (exit 2); `ALLOW_PLAINTEXT_BACKUP=1` keeps plaintext with a warning; off-host command called with the new files, failure gives exit 3 and keeps the local set; retention removes sets older than `RETENTION_DAYS` and nothing else; `NIGHTLY_NO_PRUNE=1` prunes nothing; decrypt, `sha256sum -c`, `restore.sh` into a fresh DB, `restore-drill.sh`, app boots against the restored database; wrong identity cannot decrypt; backup as `portal_app` works. |
| Nginx / PHP / Supervisor / cron | `ops-config` CI job (2.7) plus the rig HTTP checks (4.9). Cron: heartbeat advances within 2 minutes; Supervisor worker restarts after `queue:restart`. |
| `deploy.yml` | `actionlint` clean; with `DEPLOY_ENABLED` unset every job is skipped (verify on the branch run: no failed run); read of the YAML against 2.6 (pins, permissions, concurrency, environments, no secret in `run:` text, `workflow_run` guards). The SSH path cannot run without a server: OPEN. |
| Docs | `DEPLOY.md` commands executed literally in the rig (copy-paste test of sections 1-4 and 8); every path and variable name in it exists. |

### 3.4 Structure checks (inside `validate.sh`, section 2.7 item 4)

No secret literal in `ops/`, `docs/`, `.github/` (grep for `PASSWORD=` followed by a non-empty literal other than documented placeholders; the rig uses generated values); all `ops/**/*.sh` are executable in git (`git ls-files -s` mode 100755); `.gitattributes` forces `eol=lf` for `*.sh`, `*.conf`, `ops/server/cron/portal` (G18).

## 4. Rig procedure (QA, local, Windows with Docker Desktop and Git Bash)

Rig files (main session builds): `ops/server/rig/Dockerfile`, `compose.yml` (services `server`, `db` postgres 16 pinned like `ops/loadtest/compose.yml`, `mailpit` pinned like `ci.yml`), `provision.sh` (mirrors DEPLOY.md section 1 for the container), `env.rig` (no secrets). Throwaway secrets are generated at start (`openssl rand`), kept in a gitignored directory, never reused. Git Bash: prefix docker commands that pass absolute Linux paths with `MSYS_NO_PATHCONV=1`. Shell shorthand: `S="docker compose -f ops/server/rig/compose.yml exec -T"`; `D="$S -u portal-deploy server"`.

1. Static gate: `bash ops/server/validate.sh` in the image; expect all checks pass. Negative: break one setting, see it fail, revert.
2. Build and start: `docker compose -f ops/server/rig/compose.yml up -d --build`; wait for `db` healthy; `supervisorctl status` shows `nginx`, `php-fpm`, `portal-worker` (the worker may sit in a retry loop until the first release exists: expected), cron running.
3. Database (DEPLOY.md section 2): `createdb portal`; `roles.sql` as `postgres` with generated `OWNER_PASSWORD` and `APP_PASSWORD`; write `/etc/portal/{migrate,roles,backup}.env` (0600 `portal-deploy`).
4. App env: `env.rig` + generated `APP_KEY`/`DB_PASSWORD` into `/srv/portal/shared/.env` (0640 `portal-deploy:www-data`): `APP_ENV=staging`, `APP_DEBUG=false`, `APP_URL=https://portal.example.com`, `TRUSTED_HOSTS=portal.example.com`, `TRUSTED_PROXIES_NONE=true`, `SESSION_COOKIE=__Host-portal_session`, `SESSION_SECURE_COOKIE=true`, `PORTAL_HSTS_MAX_AGE=300`, `MAIL_HOST=mailpit` port 1025, placeholder `INVOICING_*`. Expect `portal:check-config` exit 0 with a seller warning and exit 1 with `--strict`.
5. Package twice: `cd web && npm ci && npm run build`, then `bash ops/deploy/package.sh /tmp/rel1.tar.gz` (G19; tracked files of `api/` without `tests`, `web/dist` as `web/`, `ops/`). Copy in with `docker compose cp`.
6. Deploy 1: `$D bash -c 'MIGRATE_ENV_FILE=... ROLES_ENV_FILE=... SKIP_BACKUP=1 RELOAD_CMD="supervisorctl signal USR2 php-fpm" ops/deploy/deploy.sh /tmp/rel1.tar.gz rel1'` (first deploy only skips the backup: staging, no database content yet). Expect steps 1-15, exit 0, `current -> releases/rel1`, FPM reloaded, worker RUNNING.
7. Smoke read-only: `SMOKE_HTTP_URL=http://portal.example.com SMOKE_CACERT=/etc/ssl/rig/cert.pem ops/deploy/smoke.sh https://portal.example.com`; all ok. Then `curl -I` of `/`, `/api/v1/health`, `/assets/<file>` against 3.3 of phase 7 design.
8. First admin: `docker compose ... exec -it -u www-data server php /srv/portal/current/api/artisan portal:create-admin admin@rig.test "Rig Admin"` with the hidden prompt (weak password refused first). Run again: exit 1. Run with `--force` and `--generate` for a second address: exit 0, password printed once. Check the audit rows via the admin API or SQL: action `user.admin_created`, actor role `system`, no password anywhere (`grep -r` the chosen and generated password over `storage/logs`, `/var/log/portal`, `supervisorctl` logs, `docker compose logs`, and `psql -c "select * from audit_log"`).
9. Security checks over HTTPS: `curl --tls-max 1.1` refused; `-H 'Host: evil.test'` no 200; unknown host handshake refused (`--connect-to evil.test:443:portal.example.com:443`); 25 login attempts, each with a DIFFERENT forged `X-Forwarded-For`, give 429 at attempt 21 (`login-ip` is 20 per minute, one bucket for the real client IP: proves the header is ignored); 13 MB POST gives 413; `Set-Cookie` has `__Host-` prefix, `Secure`, `HttpOnly`, `SameSite=Lax`, `Path=/`, no `Domain`.
10. Onboard through the real API with the admin session (contract sections for admin companies, users, products): create company "Smoke Test Co", invite a customer (the mail appears in Mailpit within seconds: proves worker and mail), accept the invitation, create one product. Smoke with `SMOKE_EMAIL`, `SMOKE_PASSWORD`, `SMOKE_WRITE=1`, `SMOKE_ORDER=1`: login, catalog, orders, quotes, invoices, quote and order created. Staff issues the invoice for that order; rerun with `SMOKE_REQUIRE_PDF=1`: PDF ok.
11. Deploy 2: rebuild a tarball with a trivial change (a text file in `ops/`), `rel2`: pre-deploy backup exists (encrypted), `previous -> rel1`, the cookie jar from step 10 is still logged in (`/me` 200): sessions survive an ordinary deploy.
12. Failing deploys: (a) `.env` copy with `APP_DEBUG=true`: stops at step 5, exit 1, `current` unchanged, no backup made, smoke still green; (b) tarball with an injected migration that throws: stops at step 7, backup exists, `current` unchanged, release directory gone, smoke green; (c) `REVOKE` of a required grant by hand: stops at step 8 (grant verification), unchanged; restore the grant by re-running `roles.sql`.
13. Rollback: `ops/deploy/rollback.sh` returns to `rel1`, smoke green, `rollback.sh` again flips to `rel2`.
14. Permissions: as `www-data` read `$rel/api/bootstrap/cache/config.php`; as `portal-deploy` and as `www-data` append to today's `storage/logs/laravel-*.log` after both ran an artisan command; `ls -l` shows group `www-data` on new files.
15. Debug off, no stack traces: `docker compose stop db`; `curl` an API route with a session cookie and `/api/v1/health/ready`: JSON `Server Error` 500 and 503 with no trace, path or SQL text; check the log has the line with `request_id` and no bound values; start `db` again. Set `APP_DEBUG=true` in a copy of `.env`: HTTP answers 500 (guard) and `check-config` exits 1; restore.
16. Worker and scheduler: request a password reset for the admin: the mail reaches Mailpit; `portal:health --strict` is green within 2 minutes (cron heartbeat); dispatch a failing closure job: log shows `Queue job failed` and `portal:health --strict` exits 1, `queue:flush`, green again; `queue:restart` makes the worker exit and Supervisor start it.
17. Backups: run `nightly.sh` as `portal-deploy` with an `age` recipient generated for the rig (identity kept in a rig-only volume): `.age` files, no plaintext; unset recipient gives exit 2 and nothing left; `OFFSITE_CMD='cp ... /var/backups/offsite/'` copies; an old set (`touch -d`) is pruned; then decrypt, `sha256sum -c`, `restore.sh` into `portal_restored`, `roles.sql` on it, `restore-drill.sh`, `DB_DATABASE=portal_restored php artisan portal:health` and `migrate:status`, extract the files archive and diff against `storage/app/private/quotes`. Append the result to `docs/ops/restore-log.md`.
18. Teardown: `docker compose ... down -v`; `git status` shows no rig secrets or generated files. Results go to `docs/phase-8-results.md` (QA), with each step marked pass or fail and the command output.

## 5. Gate and item mapping

Legend: LOCAL = proven in the rig/CI now; INFRA = needs a real server, domain, provider or users; LIST = checklist item for the user.

### 5.1 Phase 8 test gate (`docs/PLAN.md`)

| Gate item | Local part | Still OPEN (needs real infra) | Class |
| --- | --- | --- | --- |
| Deploy to staging from CI works; rollback works | `deploy.sh`, `rollback.sh`, `deploy.yml` (actionlint, inert guard), failing-deploy and rollback drills (rig steps 6, 11-13) | First real run: SSH key, pinned host key, GitHub Environments, DEPLOY_ENABLED, rollback via workflow | LOCAL + INFRA |
| Smoke: health, login, catalog, order, quote, PDF | `smoke.sh` green in the rig with writes (steps 7, 10) | Same against the public staging URL from the runner | LOCAL + INFRA |
| Real mail provider sends (SPF/DKIM pass); worker processes mail | Worker config, mail through Mailpit, failed-job and heartbeat signals (step 16) | Provider account, DNS records, a Gmail/Outlook header check | LOCAL (worker) + INFRA (SPF/DKIM) |
| Backup restored into a fresh DB and app runs against it | Encrypt, restore, drill, app boot (step 17); CI `ops-drill` | Same on the real server and real off-host storage; restore log entry | LOCAL + INFRA |
| HTTPS enforced, secure cookies, `APP_DEBUG=false`, no stack traces | Self-signed TLS, redirect, headers, cookies, forced 500, guard (steps 7, 9, 15) | Real certificate (certbot), real HSTS ramp, CSP Report-Only then enforce on staging with a browser | LOCAL + INFRA |
| 2-3 real users complete a task (UAT); feedback logged | Guides and the feedback template `docs/phase-8-uat.md` exist | Staging, users, the sessions themselves | LIST |

The Progress box for Phase 8 stays unticked until staging exists and the user confirms.

### 5.2 Phase 7 section 1.2 items

| ID | Item | Class | Where |
| --- | --- | --- | --- |
| D01 | Real proxy IPs / `TRUSTED_HOSTS` / TLS / redirect | LOCAL (config shape: `TRUSTED_PROXIES_NONE`, hosts, 444 default server, redirect, self-signed TLS) + INFRA (real hostname, real certificate) | A12, rig 4 and 9 |
| D02 | Nginx headers, body limit, `server_tokens`, gzip, caching, `X-Powered-By`, coarse `limit_req` | LOCAL (`portal.conf`; gzip and `limit_req` added by G11; `X-Powered-By` removed by `expose_php=0` plus Laravel) | 2.7, rig 7 and 9 |
| D03 | PHP settings, opcache, dedicated PDF pool | LOCAL; PDF pool = NO (A15, measured) | `ops/server/php/*` |
| D04 | `roles.sql` on the real DB and re-run after every migrate, `pg_trgm` CREATE | LOCAL (deploy step 8 plus `check-grants.sql`, `verify-roles.sh` in CI) + INFRA (apply on the real or managed server; `CREATE EXTENSION pg_trgm` as migration role verified on managed Postgres) | A7, A8 |
| D05 | Scheduler cron and Supervisor worker | LOCAL (rig cron and Supervisor, heartbeat) + INFRA (real host) | `ops/server/cron/portal`, `supervisor/` |
| D06 | Production `.env` | LOCAL (shape, `check-config` gate) + LIST (real values, sealed `APP_KEY` copy) | `docs/ops/env.production.example` |
| D07 | Backups on real storage with off-host copy and fresh-DB restore | LOCAL (`nightly.sh`, drill) + INFRA (real off-host target, real restore) | 2.5 |
| D08 | Error-tracking decision | LOCAL (decision: no SDK, log-based alerting) + INFRA (alert channel) | A18, 2.8 |
| D09 | Audit retention decision and privileged purge | LIST (user decides period; purge needs a privileged role, not built; recorded in `DEPLOY.md` as a post-launch task) | Q4 |
| D10 | First admin procedure; announce session end | LOCAL (`portal:create-admin`, A9 note) + LIST (announcement text) | 2.2, A9 |
| D11 | CSP Report-Only on staging, then enforce | LOCAL (both snippet variants pass `nginx -t`, enforcing header tested in rig) + INFRA (browser walk on staging) | 2.9 |
| D12 | HTTP-to-HTTPS curl checklist: headers, cookies, 413, Host rejection, XFF overwrite | LOCAL (rig step 9, smoke checks 3-7) + INFRA (repeat on staging) | 2.4 |

### 5.3 Phase 7 section 1.1 items marked P8

| ID | Class |
| --- | --- |
| S01 real proxy IPs, S02 real host values | LOCAL (rig values, flag) + INFRA (real values) |
| S05, S06 SPA headers and CSP in Nginx | LOCAL (Report-Only and enforcing variants) + INFRA (staging browser walk) |
| S07 HSTS enabled | LOCAL (value path tested) + INFRA (ramp on the real domain) |
| S08 secure cookie values, S09 `APP_DEBUG=false` | LOCAL (rig `env.rig`, guard negative tests) + INFRA (real `.env`) |
| S28 apply roles on the real DB | LOCAL (rig database) + INFRA (real database) |
| S31 legal review of invoice wording, VAT rate, numbering | LIST (user, go-live blocker) |

### 5.4 Launch checklist items that are LIST only (no engineering)

Real `INVOICING_*` and VAT rate (then `portal:check-config --strict` passes), legal sign-off, real catalog import through the admin import with a hand check, monitored `QUOTES_NOTIFY_ADDRESS`, security contact in `docs/SECURITY.md`, UAT recruiting and `docs/phase-8-uat.md`, off-host backup account, uptime monitor account, audit retention period.

## 6. Gaps found in the existing files (fix before QA starts)

Reviewed: `ops/deploy/*.sh`, `ops/server/*`, `docs/DEPLOY.md`, `ops/backup/*`. Severity: H breaks a deploy or weakens a stated control, M visible defect, L polish.

| # | File | Gap | Sev | Required change |
| --- | --- | --- | --- | --- |
| G1 | `docs/DEPLOY.md` section 1 | `portal-deploy` is not added to group `www-data`, yet it must read the `.env` it created and write `shared/storage` (770 `www-data`) and `/var/log/portal`. | H | `usermod -aG www-data portal-deploy`. |
| G2 | `docs/DEPLOY.md` section 1, `deploy.sh` | `releases/` and `storage/` are not setgid. New release directories get group `portal-deploy` with mode 750/640 (umask 027), so `www-data` (Nginx and FPM) cannot read the code, `bootstrap/cache` or the SPA: every request would fail. | H | `chmod 2750 /srv/portal/releases`, `chmod g+s` on `shared/storage` tree; `deploy.sh` asserts the release group is `www-data` after unpack and `chgrp -R` if not. |
| G3 | `deploy.sh`, `portal-worker.conf`, `cron/portal` | Log files created by one user are not writable by the other (deploy artisan run vs FPM/worker/cron): `laravel-<date>.log` created first by `portal:health` as `portal-deploy` (umask 027, group `portal-deploy`) makes logging fail for `www-data`, and the reverse. | H | Umask 002 everywhere (A2): `deploy.sh` artisan steps `umask 002`; Supervisor `umask=002`; cron `sh -c 'umask 002; ...'`; systemd `UMask=0002` drop-in for `php8.3-fpm`; QA rig step 14. |
| G4 | `docs/DEPLOY.md` | `/var/log/portal` is 750 `www-data`: `portal-deploy` cannot write `backup.log` (cron redirect fails, backup never runs). | H | 770 setgid `www-data`. |
| G5 | `deploy.sh` step 7 | No grant verification after `roles.sql` (Phase 7 section 15: hard step). | H | Add `ops/db/check-grants.sql` and run it (2.1). |
| G6 | `deploy.sh` | No seeding step: on a fresh database there are no roles, so `portal:create-admin` and invitations fail (`User::provision` -> `syncRoles`). | H | Step 9 of A7. |
| G7 | `rollback.sh`, `deploy.sh` | "Previous" is guessed from directory mtime; after one rollback it toggles to the bad release by accident of mtime, and a prune could in theory remove the wrong one. | M | Write `$ROOT/previous` symlink at the switch; `rollback.sh` reads it. |
| G8 | `deploy.sh` | No lock: two deploys, or a deploy during a nightly backup, can interleave. | M | `exec 9>"$ROOT/shared/deploy.lock"; flock -n 9 || die`. |
| G9 | `rollback.sh` | Target's cached config is reused as is; secrets rotated since then stay baked in. | M | Re-run `config:cache route:cache` (clean env) for the target. |
| G10 | `deploy.sh` step 8 | Caching is run in the same shell as the earlier steps; nothing asserts that owner credentials from `migrate.env` were not baked into `bootstrap/cache/config.php`. Migration runs in a subshell today (good), the assertion keeps it that way. | M | After caching: `grep -q "<owner role>"` on the cached config aborts the deploy. |
| G11 | `portal.conf` | Missing from D02: `gzip` for text, JSON and SVG; `listen 443 ssl; http2 on;` needs Nginx 1.25.1+ (Ubuntu 24.04 ships 1.24: `nginx -t` fails on `http2 on`); no coarse `limit_req`; Nginx's own 413 is HTML on `/api`. | H (http2) / M | Use `listen 443 ssl http2;` (works on 1.24 and later); add gzip; add `limit_req_zone` (http level, so the file lives in `conf.d` or the zone is declared in the include) with a generous `rate=50r/s burst=100` on the API location; `error_page 413` on the API location returning `{"message":"The request is too large."}` with `nosniff`. |
| G12 | `docs/DEPLOY.md` section 5 | Backup runs as `portal_owner`. | M | `portal_app` (verify `pg_dump` works in the rig); owner password stays in `migrate.env` only. |
| G13 | `ops/server/cron/portal` | No health cron (2.8); `schedule:run` appends every minute to `scheduler.log` without rotation. | M | Add the health line; send stdout to `/dev/null` and keep stderr in the log. |
| G14 | `ops/server/` | No log rotation for `/var/log/portal/*.log` (`php-error`, `scheduler`, `backup`). | M | `ops/server/logrotate/portal` (weekly, 8 kept, compress, `copytruncate`) installed to `/etc/logrotate.d/portal`. |
| G15 | `smoke.sh` | HSTS check is unconditional (fails during the HSTS ramp and with `PORTAL_HSTS_MAX_AGE=0`); no `SMOKE_CACERT` (only `-k`); no `SMOKE_REQUIRE_PDF`, `SMOKE_EXPECT_HSTS`. | M | Per 2.4. |
| G16 | `smoke.sh` | Missing Phase 7 section 10.3 item 11 checks: `Host` rejection, 413 behaviour, `Server`/`X-Powered-By`, cookie flags before login, `X-Frame-Options`, `Cache-Control` on the SPA entry and assets. | M | Per 2.4. |
| G17 | `docs/DEPLOY.md` section 7 | Refers to `E2E_BASE_URL`, which `e2e/playwright.config.ts` does not support. | M | Replace with the manual browser click path (2.9) or file a separate approved change. |
| G18 | repo root | `.gitattributes` exists only in `api/`; a Windows checkout with CRLF breaks `#!/usr/bin/env bash` scripts and configs inside Docker. | M | Root `.gitattributes`: `*.sh text eol=lf`, `ops/server/** text eol=lf`, `ops/db/*.sql text eol=lf`. |
| G19 | `ops/deploy/` | The tarball layout is only described in a comment; CI and QA would each package differently. | M | `ops/deploy/package.sh <out.tar.gz>` used by `deploy.yml` and the rig. |
| G20 | `docs/DEPLOY.md` section 8 | "hand it over securely and have it changed": no change-password endpoint exists. | L | Production: use the prompt; reset mail flow for a lost password. |
| G21 | `docs/DEPLOY.md` section 7 | HSTS ramp starts at 0 then 31536000. | L | Use 300, 86400, 31536000 (2.9). |
| G22 | `portal.conf` | Header comment says "two places" for the hostname, the file has three plus certificate paths. | L | Fix the comment. |

## 7. Still OPEN after this phase (needs the user)

VPS and domain, DNS, certbot certificate, GitHub Environments and secrets, first real staging deploy and rollback, mail provider with SPF/DKIM/DMARC, off-host backup target and a real restore, alert channel and uptime monitor, real invoice seller details and VAT rate, legal review, real catalog file, UAT users, security contact address, audit retention period.

## 8. Open questions for the user (default in brackets)

1. Rig base image Ubuntu 24.04 to match the planned VPS [yes]. If the VPS will be Debian 12, PHP 8.3 needs a third-party repository and the package list in DEPLOY.md changes.
2. Backup retention [14 days nightly only, as `DEPLOY.md`; `backup.md` still lists 7 daily / 4 weekly / 12 monthly as a placeholder. Say if you want the tiers implemented].
3. Alert delivery channel for uptime, `portal:health` and error logs (email, chat, pager) [none chosen; signals exist, wiring is OPEN].
4. Audit log retention period and purge procedure [keep everything for v1; decide before the log grows].
5. Add `DB::prohibitDestructiveCommands(app()->isProduction())` (one line, makes `migrate:fresh` and `db:wipe` refuse in production) [recommended, outside the plan: say yes and backend-engineer adds it with a test; it only covers `APP_ENV=production`, not staging].
6. Accept residual risk R1 (the deploy key reaches the DB superuser through `roles.env`) on a single VPS [yes for v1; wrapper hardening in A8 if you want it].

## 9. New tools to approve (not project dependencies)

OS packages on the server: `age`, `supervisor`, `certbot`, `python3-certbot-nginx`. CI and QA: `actionlint` (pinned container image digest, lint only), the rig base image `ubuntu:24.04` (pinned digest), `postgres:16` and `mailpit` images (already used). Nothing is added to `composer.json` or `package.json`.
