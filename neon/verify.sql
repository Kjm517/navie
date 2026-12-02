-- Post-install check for neon/schema.sql.
--
-- Run this in the Neon SQL Editor after schema.sql. It changes nothing and
-- answers the four questions the NOTICEs on a first run cannot:
-- did the tables, policies, grants and helper functions actually land?

-- 1. Which table holds identities on this branch?
--
-- Neon's own docs disagree: the auth-flow guide says neon_auth."user", the
-- enable-API response says neon_auth.users_sync. `neon-sql.ts` probes for this
-- at runtime; this tells you which one you have. An empty result means
-- Managed Better Auth is not enabled on this branch yet.
select 'identity table' as check, table_name as result
from information_schema.tables
where table_schema = 'neon_auth' and table_name in ('user', 'users_sync');

-- 2. Do the Data API roles exist?
-- Expect exactly: anonymous, authenticated.
select 'role' as check, rolname as result
from pg_roles
where rolname in ('authenticated', 'anonymous')
order by rolname;

-- 3. Are all eight tables present, RLS on, and scoped to `authenticated`?
--
-- `roles` must read {authenticated}. A policy showing {public} is applied to
-- anonymous callers too, which is the footgun Neon's docs warn about.
select
  c.relname               as table_name,
  c.relrowsecurity        as rls_enabled,
  p.polname               as policy,
  (select array_agg(r.rolname order by r.rolname)
     from pg_roles r where r.oid = any (p.polroles)) as roles
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
left join pg_policy p on p.polrelid = c.oid
where n.nspname = 'public'
  and c.relname in ('documents', 'pages', 'elements', 'assets',
                    'quizzes', 'ink', 'user_prefs', 'admins',
                    'flashcard_decks', 'flashcards')
order by c.relname, p.polname;

-- 4. Helper functions, and who may execute them.
-- is_admin / is_staff: executable by authenticated.
-- purge_user_data: NOT executable by authenticated -- the Worker runs it as
-- owner, so a stolen admin JWT cannot wipe an account's notes on its own.
select
  p.proname                                as function,
  pg_get_function_identity_arguments(p.oid) as args,
  p.prosecdef                              as security_definer,
  coalesce(
    (select string_agg(a.privilege_type, ', ')
       from information_schema.routine_privileges a
      where a.routine_schema = 'public'
        and a.routine_name = p.proname
        and a.grantee = 'authenticated'),
    '(none)'
  ) as authenticated_may
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in ('is_admin', 'is_staff', 'purge_user_data')
order by p.proname;

-- 5. Does the bytea round trip survive this branch's Data API?
--
-- Only the SQL half -- the half that has never been the problem. The real
-- check is through the Data API with a real JWT: insert a row whose `bytes`
-- is a \x hex literal, read it back, and compare. Neon reimplemented PostgREST
-- in Rust, and a silent bytea mangling is what made every drawing decode to
-- zero strokes the last time this moved. See docs/neon-migration.md.
select
  'bytea round trip (sql only)' as check,
  (decode('00ff10a5', 'hex') = '\x00ff10a5'::bytea) as ok;
