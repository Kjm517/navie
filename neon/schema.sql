-- Notably sync schema for Neon Postgres (Data API + Managed Better Auth).
--
-- Run once in: Neon Console -> SQL Editor, AFTER enabling the Data API with
-- Managed Better Auth on the branch. Enabling it first installs the `auth`
-- helper schema and applies the default grants this file then tops up.
--
-- Ported from supabase/schema.sql. Four things changed, all forced by Neon:
--
--   1. `user_id` is TEXT, not UUID. Better Auth mints its own id format, and
--      `auth.uid()` on Neon returns NULL for any `sub` that is not a valid
--      UUID. `auth.user_id()` returns the raw `sub` as text, so that is what
--      every policy compares against.
--   2. No `references auth.users(id)`. There is no `auth.users` on Neon; the
--      managed tables are `neon_auth.user` / `neon_auth.session` /
--      `neon_auth.account`, owned by the auth service. We do not put foreign
--      keys into a table we do not own, so account deletion cleanup is the
--      Worker's job (see "Deleting a user" at the bottom of this file).
--   3. Policies are scoped `to authenticated`. The Data API runs
--      unauthenticated requests as `anonymous`; an unscoped policy would be
--      evaluated for that role too.
--   4. No `service_role`. Neon has no equivalent GoTrue role. Worker-side
--      privileged work connects as the branch owner over the serverless
--      driver instead, which bypasses RLS by ownership.

-- This file is written to be re-runnable, which means `drop policy if exists`
-- and `create table if not exists` throughout. On a FIRST run there is nothing
-- to drop, so Postgres raises a NOTICE per policy -- 'policy "own documents"
-- for relation "public.documents" does not exist, skipping'. The Neon SQL
-- Editor shows those as amber toasts that look exactly like failures. They are
-- not: the run that produces them is the run that creates everything.
--
-- Nothing below depends on a NOTICE being visible, so turn them down and let a
-- clean run read clean. Real problems are WARNING or above and still show.
set client_min_messages = warning;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table if not exists public.documents (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create table if not exists public.pages (
  id text primary key,
  user_id text not null,
  document_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create table if not exists public.elements (
  id text primary key,
  user_id text not null,
  page_id text,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create table if not exists public.assets (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create table if not exists public.quizzes (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- Per-page packed stroke blob. `storage`/`remote_key` point at R2 when a page
-- is too large to sit inline, exactly as before.
create table if not exists public.ink (
  page_id text not null,
  user_id text not null,
  bytes bytea not null default '\x',
  storage text not null default 'inline' check (storage in ('inline', 'r2')),
  remote_key text,
  updated_at timestamptz not null default now(),
  primary key (user_id, page_id)
);

create table if not exists public.user_prefs (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

-- ---------------------------------------------------------------------------
-- Indexes
--
-- RLS hides other accounts, but Postgres still cannot use these without the
-- user_id predicate spelled out in the query, so the store keeps sending
-- `.eq('user_id', uid)` even though the policy already implies it.
-- ---------------------------------------------------------------------------

create index if not exists documents_user_updated on public.documents (user_id, updated_at);
create index if not exists pages_user_doc_updated on public.pages (user_id, document_id, updated_at);
create index if not exists elements_user_page_updated on public.elements (user_id, page_id, updated_at);
create index if not exists assets_user_updated on public.assets (user_id, updated_at);
create index if not exists quizzes_user_updated on public.quizzes (user_id, updated_at);
create index if not exists ink_user_updated on public.ink (user_id, updated_at);
create index if not exists user_prefs_user_updated on public.user_prefs (user_id, updated_at);

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------

alter table public.documents  enable row level security;
alter table public.pages      enable row level security;
alter table public.elements   enable row level security;
alter table public.assets     enable row level security;
alter table public.quizzes    enable row level security;
alter table public.ink        enable row level security;
alter table public.user_prefs enable row level security;

drop policy if exists "own documents"  on public.documents;
drop policy if exists "own pages"      on public.pages;
drop policy if exists "own elements"   on public.elements;
drop policy if exists "own assets"     on public.assets;
drop policy if exists "own quizzes"    on public.quizzes;
drop policy if exists "own ink"        on public.ink;
drop policy if exists "own user_prefs" on public.user_prefs;

-- `to authenticated` is load-bearing: Neon's docs warn that a policy which can
-- evaluate to true while auth.user_id() is NULL hands every row to anonymous
-- callers. Equality against a not-null column plus the role scope closes both
-- halves of that.
create policy "own documents" on public.documents
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own pages" on public.pages
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own elements" on public.elements
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own assets" on public.assets
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own quizzes" on public.quizzes
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own ink" on public.ink
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own user_prefs" on public.user_prefs
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());

-- ---------------------------------------------------------------------------
-- Grants
--
-- Enabling the Data API grants `authenticated` on the public schema, but only
-- for objects that existed at the time. Anything created by this file needs
-- saying again. RLS is what actually scopes the rows; these only open the door.
-- ---------------------------------------------------------------------------

grant usage on schema public to authenticated, anonymous;

grant select, insert, update, delete on public.documents  to authenticated;
grant select, insert, update, delete on public.pages      to authenticated;
grant select, insert, update, delete on public.elements   to authenticated;
grant select, insert, update, delete on public.assets     to authenticated;
grant select, insert, update, delete on public.quizzes    to authenticated;
grant select, insert, update, delete on public.ink        to authenticated;
grant select, insert, update, delete on public.user_prefs to authenticated;

-- `anonymous` gets nothing. Signed-out devices are local-only by design.

-- ---------------------------------------------------------------------------
-- Flashcards
--
-- Two tables rather than one document with an array of cards: a review
-- updates exactly one card, and a deck of 300 cards studied twice a day would
-- otherwise rewrite the whole blob on every answer -- and lose a review made
-- on another device in the same session, because last-writer-wins applies to
-- the whole row.
--
-- `deck_id` lives inside `data`, like every other nested id except pages and
-- elements. Those two earned real columns because the client filters on them;
-- cards are always pulled for the whole account at once.
-- ---------------------------------------------------------------------------

create table if not exists public.flashcard_decks (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create table if not exists public.flashcards (
  id text primary key,
  user_id text not null,
  data jsonb not null default '{}',
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create index if not exists flashcard_decks_user_updated
  on public.flashcard_decks (user_id, updated_at);
create index if not exists flashcards_user_updated
  on public.flashcards (user_id, updated_at);

alter table public.flashcard_decks enable row level security;
alter table public.flashcards      enable row level security;

drop policy if exists "own flashcard_decks" on public.flashcard_decks;
drop policy if exists "own flashcards"      on public.flashcards;

create policy "own flashcard_decks" on public.flashcard_decks
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());
create policy "own flashcards" on public.flashcards
  for all to authenticated
  using (user_id = auth.user_id()) with check (user_id = auth.user_id());

grant select, insert, update, delete on public.flashcard_decks to authenticated;
grant select, insert, update, delete on public.flashcards      to authenticated;

-- ---------------------------------------------------------------------------
-- Admins -- single source of truth for staff console access
--
-- Bootstrap the first admin after signing that account up through the app
-- (SQL Editor runs as the branch owner, so RLS does not apply):
--   insert into public.admins (user_id, email, role)
--   select id, email, 'admin' from neon_auth."user" where email = 'you@example.com';
--
-- If `neon_auth."user"` does not exist on your branch, try
-- `neon_auth.users_sync` -- Neon's own docs disagree about which name is
-- current. This settles it:
--   select table_name from information_schema.tables
--   where table_schema = 'neon_auth';
-- ---------------------------------------------------------------------------

create table if not exists public.admins (
  user_id text primary key,
  email text,
  role text not null default 'admin' check (role in ('admin', 'viewer')),
  created_at timestamptz not null default now(),
  created_by text
);

create index if not exists admins_email on public.admins (email);

alter table public.admins enable row level security;

-- Policies on public.admins ask "is the caller an admin?", and asking that
-- with a bare `exists (select 1 from public.admins ...)` inside a policy on
-- public.admins is 42P17 infinite recursion. security definer reads the table
-- without re-entering RLS.
--
-- Admin comes from either place:
--   1. a public.admins row with role 'admin' (the console's Team page), or
--   2. the Role column in Neon Console -> Auth -> Users set to admin.
-- (2) is read here and nowhere else: the Worker asks this function rather
-- than repeating the rule. Better Auth stores roles comma-separated
-- ("admin,user") and a banned user never counts. The identity table is
-- probed first because some branches only have neon_auth.users_sync, which
-- has no role column (see resolveIdentityTable in worker/src/neon-sql.ts).
create or replace function public.is_admin(uid text default auth.user_id())
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  neon_admin boolean := false;
begin
  if uid is null then
    return false;
  end if;
  if exists (
    select 1 from public.admins a
    where a.user_id = uid and a.role = 'admin'
  ) then
    return true;
  end if;
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'neon_auth' and table_name = 'user'
      and column_name in ('role', 'banned')
    having count(*) = 2
  ) then
    execute $q$
      select exists (
        select 1 from neon_auth."user" u
        where u.id::text = $1
          and u.banned is not true
          and 'admin' = any(string_to_array(replace(coalesce(u.role, ''), ' ', ''), ','))
      )
    $q$ into neon_admin using uid;
  end if;
  return coalesce(neon_admin, false);
end;
$$;

revoke all on function public.is_admin(text) from public;
grant execute on function public.is_admin(text) to authenticated;

create or replace function public.is_staff(uid text default auth.user_id())
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.admins a
    where a.user_id = uid and a.role in ('admin', 'viewer')
  ) or public.is_admin(uid);
$$;

revoke all on function public.is_staff(text) from public;
grant execute on function public.is_staff(text) to authenticated;

drop policy if exists "admins read own" on public.admins;
drop policy if exists "admins read all" on public.admins;
drop policy if exists "admins insert"   on public.admins;
drop policy if exists "admins update"   on public.admins;
drop policy if exists "admins delete"   on public.admins;

-- Own row without is_admin() -- needed for the membership check itself.
create policy "admins read own" on public.admins
  for select to authenticated using (user_id = auth.user_id());

create policy "admins read all" on public.admins
  for select to authenticated using (public.is_staff());

create policy "admins insert" on public.admins
  for insert to authenticated with check (public.is_admin());

create policy "admins update" on public.admins
  for update to authenticated using (public.is_admin());

create policy "admins delete" on public.admins
  for delete to authenticated using (public.is_admin());

grant select, insert, update, delete on public.admins to authenticated;

-- ---------------------------------------------------------------------------
-- Deleting a user
--
-- Supabase had `public.admin_delete_auth_user(uuid)`, a security definer
-- function that ran `delete from auth.users`. There is no equivalent here:
-- identity lives in `neon_auth`, owned by the managed auth service, and SQL
-- cannot be trusted to cascade it.
--
-- Account deletion is therefore a two-step the Worker owns:
--   1. delete the identity via the Neon management API
--      (DELETE /projects/{project_id}/branches/{branch_id}/auth/users/{id}),
--   2. delete this user's rows here, as the branch owner.
--
-- This function is only step 2, and it is deliberately not callable by
-- `authenticated` -- the Worker runs it as owner after step 1 succeeds, so a
-- stolen admin JWT cannot wipe an account's notes on its own.
-- ---------------------------------------------------------------------------

create or replace function public.purge_user_data(target text)
returns void
language plpgsql
as $$
begin
  if target is null or target = '' then
    raise exception 'target is required.';
  end if;
  delete from public.flashcards      where user_id = target;
  delete from public.flashcard_decks where user_id = target;
  delete from public.ink        where user_id = target;
  delete from public.elements   where user_id = target;
  delete from public.pages      where user_id = target;
  delete from public.documents  where user_id = target;
  delete from public.assets     where user_id = target;
  delete from public.quizzes    where user_id = target;
  delete from public.user_prefs where user_id = target;
  delete from public.admins     where user_id = target;
end;
$$;

revoke all on function public.purge_user_data(text) from public;
