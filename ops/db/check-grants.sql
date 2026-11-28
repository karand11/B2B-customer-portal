-- Verifies the least-privilege model on the REAL database (Phase 8 deploy step 7). Read-only; fails on the first problem.
--
--   psql -X -q -v ON_ERROR_STOP=1 -d <database> [-v owner_role=portal_owner -v app_role=portal_app] -f ops/db/check-grants.sql
--
-- It checks what roles.sql promises, so a migration that recreated a table (and silently lost a revoke) fails the deploy.
\if :{?owner_role}
\else
  \set owner_role portal_owner
\endif
\if :{?app_role}
\else
  \set app_role portal_app
\endif

-- psql does not substitute variables inside a $$ block: hand the role names over as session settings.
SELECT set_config('portal.app_role', :'app_role', false), set_config('portal.owner_role', :'owner_role', false) \gset

DO $$
DECLARE
  app   text := current_setting('portal.app_role');
  own   text := current_setting('portal.owner_role');
  bad   text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = app) THEN RAISE EXCEPTION 'role % does not exist (run ops/db/roles.sql)', app; END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = app AND (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
    RAISE EXCEPTION 'role % has superuser/createdb/createrole/replication/bypassrls', app;
  END IF;

  SELECT string_agg(tablename, ', ') INTO bad FROM pg_tables
   WHERE schemaname = 'public' AND tableowner <> own;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'tables not owned by %: %', own, bad; END IF;

  SELECT string_agg(t.tablename || ':' || x.p, ', ') INTO bad
    FROM pg_tables t CROSS JOIN (VALUES ('TRUNCATE'), ('TRIGGER'), ('REFERENCES')) AS x(p)
   WHERE t.schemaname = 'public' AND has_table_privilege(app, format('public.%I', t.tablename), x.p);
  IF bad IS NOT NULL THEN RAISE EXCEPTION '% holds forbidden privileges: %', app, bad; END IF;

  IF to_regclass('public.audit_log') IS NOT NULL AND (
       has_any_column_privilege(app, 'public.audit_log', 'UPDATE') OR has_table_privilege(app, 'public.audit_log', 'DELETE')) THEN
    RAISE EXCEPTION '% can UPDATE or DELETE audit_log (re-run ops/db/roles.sql after the migration)', app;
  END IF;
  IF to_regclass('public.audit_log') IS NOT NULL AND NOT has_table_privilege(app, 'public.audit_log', 'INSERT') THEN
    RAISE EXCEPTION '% cannot INSERT into audit_log', app;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid JOIN pg_roles u ON u.oid = m.member
              WHERE u.rolname = app AND r.rolname IN ('pg_execute_server_program', 'pg_read_server_files', 'pg_write_server_files', 'pg_read_all_data', 'pg_write_all_data')) THEN
    RAISE EXCEPTION '% is a member of a powerful built-in role', app;
  END IF;
  IF to_regclass('public.orders') IS NOT NULL AND NOT (has_table_privilege(app, 'public.orders', 'SELECT') AND has_table_privilege(app, 'public.orders', 'INSERT') AND has_table_privilege(app, 'public.orders', 'UPDATE')) THEN
    RAISE EXCEPTION '% lacks SELECT/INSERT/UPDATE on orders (the app would fail)', app;
  END IF;

  IF has_schema_privilege(app, 'public', 'CREATE') THEN RAISE EXCEPTION '% can CREATE objects in schema public', app; END IF;

  IF EXISTS (SELECT 1 FROM pg_database d, aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a
              WHERE d.datname = current_database() AND a.grantee = 0 AND a.privilege_type = 'CONNECT') THEN
    RAISE EXCEPTION 'CONNECT on this database is still granted to PUBLIC';
  END IF;
END $$;
\echo 'grants OK'
