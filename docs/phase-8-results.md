# Phase 8 results (prepare-only)

Phase 8 prepared everything for deployment and rehearsed it on a throwaway server container. **No real server, domain or mail
provider exists yet**, so the infrastructure-dependent gate items below stay OPEN. Design: `docs/phase-8-design.md`.
Procedure: `docs/DEPLOY.md`.

## Rehearsal (`bash ops/server/rig/drill.sh`, last run: all steps passed)
A Debian container with the real `ops/server/` files (Nginx with a self-signed certificate for `portal.rig.test`, PHP-FPM, Supervisor)
plus Postgres 16, `APP_ENV=staging` (the production guard applies), the DB roles from `ops/db/roles.sql`.

| Step | Proven |
| --- | --- |
| 1-2 | Release packaged by `ops/deploy/package.sh`; `nginx -t` and `php-fpm -t` pass; roles created |
| 3 | `deploy.sh`: check-config, age-encrypted pre-deploy backup (no plaintext left), 31 migrations as the owner role, `roles.sql` + `check-grants.sql`, seeding (roles, categories only), caches (no owner credentials in them), health, atomic switch, FPM reload. `smoke.sh`: HTTP to HTTPS 301, health/ready, CSP, nosniff, 401 without a session, request id, HSTS, no-cache entry page, no `Server` version, 404 without a stack trace, foreign Host refused, 13 MB body refused with a JSON 413, `/.env` and `/.git` not served, login without CSRF refused |
| 3 | Queue worker (`supervisorctl start portal-worker`) runs |
| 4 | Customer created; `portal:create-admin --generate` works, a second admin is refused without `--force`; signed-in smoke (login, Secure `__Host-` cookie, catalog, orders, quotes, invoices) and a quote write |
| 5 | Second release B deployed; A kept as `previous` |
| 6 | A deliberately failing migration: deploy exits non-zero, release B keeps serving, the half-built release is removed |
| 7 | `rollback.sh` switches back to A; smoke passes |
| 8 | The encrypted backup is decrypted with the private key, the checksum verified, restored into a fresh database |

## Defects the rehearsal and design review caught before any real server did
Duplicate `gzip on;` (Nginx would not start); `..` in `SCRIPT_FILENAME` (every API call 404); `http2 on;` needs Nginx 1.25.1+ (Ubuntu 24.04 ships 1.24);
releases not readable by `www-data`; no group/umask plan for logs; no grant verification after `roles.sql`; no seeding step (a fresh database had no
roles); `previous` guessed from directory times; no deploy lock; psql variables not available inside `DO $$` in `check-grants.sql`;
CRLF line endings would break scripts on Linux (root `.gitattributes` added); the first backup of a fresh database is empty (the drill restores the latest set).

## Security review (read-only agent) and fixes
High: a fork PR from a branch named `main` could auto-deploy to staging (workflow now requires a push to this repository's `main`, a commit that is on `main`,
a 40-character SHA and a green CI run of that push); `www-data` could write the release tree and reach the deploy user through cron/artisan (the tree is locked
`g-w,o-rwx` before the switch; the drill asserts `www-data` cannot write it).
Medium: env files were sourced as shell, so an unquoted `OFFSITE_CMD` or a `$` in a password broke or hijacked backups (now parsed as data, drilled with
`OFFSITE_CMD`); Nginx logged reset/invitation tokens (access log without the query string, drilled); logrotate skipped group-writable log dir (`su www-data www-data`);
stale plaintext work directories after a hard kill (removed at the next start); `workflow_dispatch` could deploy an unmerged SHA (must be on `main`; set the
environments' deployment branches to `main` only, `docs/DEPLOY.md`).
Low, fixed: predictable `/tmp` upload (now `/srv/portal/incoming`, 0700), `APP_ENV="production"` quoting, `create-admin` email re-check inside the lock, `check-grants.sql`
(column-level UPDATE, bypassrls, powerful built-in roles, positive privileges), package excludes anchored (mail templates ship), smoke password file cleanup,
httpoxy header, offsite command no longer inherits `PGPASSWORD`, `visudo -c`.
Accepted for v1 (documented): the CI deploy key can reach `roles.env` (the DB superuser) through `portal-deploy` (design R1); age encrypts to a public key, so make the
off-site store write-only for this server; `disable_functions` / `open_basedir` not set (risk of breaking PDF/mail; revisit with a staging test).

## Gates run for this phase
- API: Pest 3060 passed / 25 skipped (33 new: `portal:create-admin` 31, production seeding 2), Pint clean.
- Web: lint clean, 754 tests pass (one checkout test timed out once under heavy CPU load and passed 4/4 alone: known load-sensitive, not related to this phase).
- `actionlint` clean on `ci.yml` and `deploy.yml`; new CI job `ops-config` parses scripts, runs `nginx -t` (Nginx 1.24) and `php-fpm -tt`.

## Test gate status
| Gate item | Status |
| --- | --- |
| Deploy to staging from CI works; rollback works | Scripts and workflow proven in the rehearsal; **OPEN: first real staging run** |
| Smoke test: health, login, catalog, order, quote, PDF | Passes in the rehearsal (PDF skipped: the smoke customer had no invoice; use `SMOKE_REQUIRE_PDF=1` on staging); **OPEN on real staging** |
| Real mail provider sends (SPF/DKIM pass); worker processes mail | **OPEN** (no provider or domain); worker proven running |
| Backup restored into a fresh DB and the app runs against it | Proven in the rehearsal and earlier drills; **OPEN on the real server** |
| HTTPS enforced, secure cookies, `APP_DEBUG=false`, no stack traces | Proven in the rehearsal; **OPEN on real staging** |
| 2-3 real users complete a task (UAT) | **OPEN** (`docs/phase-8-uat.md` is the log) |

## Needed from you
VPS and domain, mail provider and DNS, real invoice seller details and VAT rate, legal review of the invoice wording, real catalog file,
UAT users, a security contact address (`docs/SECURITY.md`), alert channel, backup off-host target and the age key holder.
Open decisions are listed in `docs/phase-8-design.md` section 8.
