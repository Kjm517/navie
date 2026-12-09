/**
 * Owner-level SQL, over Neon's HTTP driver.
 *
 * Three jobs only, all of which the Data API cannot do:
 *
 *  - reading `neon_auth`, the schema the managed auth service owns (the Data
 *    API exposes `public`),
 *  - running `public.purge_user_data`, which is deliberately not granted to
 *    `authenticated` so that a stolen admin JWT cannot wipe an account's
 *    notes on its own,
 *  - confirming a staff revocation that RLS may have silently refused (see
 *    `deleteAdminAsOwner`).
 *
 * This connects as the branch owner, which **bypasses RLS by ownership**.
 * Nothing in here may take a user-supplied uid and act on it without the
 * caller having already proven admin rights.
 *
 * `NEON_DATABASE_URL` is a Worker secret. It is the one credential in this
 * codebase that can read every account's rows.
 */

import { neon } from '@neondatabase/serverless';

export interface AuthUserRow {
  id: string;
  email?: string;
  displayName?: string;
}

/** The HTTP query function `neon()` hands back for a connection string. */
type NeonSql = ReturnType<typeof connect>;

function connect(databaseUrl: string | undefined) {
  const url = (databaseUrl ?? '').trim();
  if (!url) {
    throw new Error(
      'NEON_DATABASE_URL is not configured. Run: wrangler secret put NEON_DATABASE_URL',
    );
  }
  return neon(url);
}

/**
 * Which table holds identities on this branch.
 *
 * Neon's own docs disagree: the auth-flow guide uses `neon_auth."user"`, while
 * the enable-API response reports a table named `users_sync`. Rather than pick
 * one and break on the other branch, probe once per isolate and remember.
 */
let identityTable: 'user' | 'users_sync' | null = null;

async function resolveIdentityTable(
  sql: NeonSql,
): Promise<'user' | 'users_sync'> {
  if (identityTable) return identityTable;
  const rows = (await sql`
    select table_name
    from information_schema.tables
    where table_schema = 'neon_auth'
      and table_name in ('user', 'users_sync')
  `) as Array<{ table_name: string }>;
  const names = new Set(rows.map((r) => r.table_name));
  if (names.has('user')) identityTable = 'user';
  else if (names.has('users_sync')) identityTable = 'users_sync';
  else {
    throw new Error(
      'Found neither neon_auth."user" nor neon_auth.users_sync. Is Managed Better Auth enabled on this branch?',
    );
  }
  return identityTable;
}

/** Identities whose email, name or id contains [query], case-insensitively. */
export async function queryAuthUsers(
  databaseUrl: string | undefined,
  query: string,
  limit = 50,
): Promise<AuthUserRow[]> {
  const sql = connect(databaseUrl);
  const table = await resolveIdentityTable(sql);
  const needle = `%${query.trim()}%`;
  const cap = Math.min(200, Math.max(1, limit));

  // Two literal statements rather than an interpolated identifier: a table
  // name cannot be a bind parameter, and this is not the place to start
  // concatenating SQL.
  const rows = (
    table === 'user'
      ? await sql`
          select id, email, name
          from neon_auth."user"
          where email ilike ${needle} or name ilike ${needle} or id ilike ${needle}
          order by email
          limit ${cap}
        `
      : await sql`
          select id, email, name
          from neon_auth.users_sync
          where email ilike ${needle} or name ilike ${needle} or id ilike ${needle}
          order by email
          limit ${cap}
        `
  ) as Array<{ id: string; email?: string | null; name?: string | null }>;

  return rows.map((r) => ({
    id: r.id,
    email: r.email ?? undefined,
    displayName: r.name ?? undefined,
  }));
}

/**
 * The identity with exactly this id, or null when there is none.
 *
 * Read as owner, so a null is a confirmed absence -- which is what the
 * deletion path needs after the management API answers 404, a status that
 * also covers a wrong project or branch id.
 */
export async function findAuthUserById(
  databaseUrl: string | undefined,
  uid: string,
): Promise<AuthUserRow | null> {
  const target = uid.trim();
  if (!target) throw new Error('uid is required.');
  const sql = connect(databaseUrl);
  const table = await resolveIdentityTable(sql);
  const rows = (
    table === 'user'
      ? await sql`select id, email, name from neon_auth."user" where id = ${target} limit 1`
      : await sql`select id, email, name from neon_auth.users_sync where id = ${target} limit 1`
  ) as Array<{ id: string; email?: string | null; name?: string | null }>;
  const r = rows[0];
  if (!r) return null;
  return {
    id: r.id,
    email: r.email ?? undefined,
    displayName: r.name ?? undefined,
  };
}

/**
 * Deletes every row this user owns in `public`.
 *
 * Step 2 of account deletion; step 1 is `deleteNeonUser`. Callers must have
 * verified admin rights — this runs as the owner and RLS does not apply.
 */
export async function purgeUserData(
  databaseUrl: string | undefined,
  uid: string,
): Promise<void> {
  const target = uid.trim();
  if (!target) throw new Error('uid is required.');
  const sql = connect(databaseUrl);
  await sql`select public.purge_user_data(${target})`;
}

/**
 * Deletes [uid]'s `public.admins` row as owner. True if a row was removed;
 * false means none existed -- which, unlike a zero-row Data API delete, is a
 * confirmed absence rather than a possible RLS refusal.
 */
export async function deleteAdminAsOwner(
  databaseUrl: string | undefined,
  uid: string,
): Promise<boolean> {
  const target = uid.trim();
  if (!target) throw new Error('uid is required.');
  const sql = connect(databaseUrl);
  const rows = (await sql`
    delete from public.admins where user_id = ${target} returning user_id
  `) as Array<{ user_id: string }>;
  return rows.length > 0;
}

/** Role for [uid] from `public.admins`, read as owner (RLS bypassed). */
export async function adminRoleAsOwner(
  databaseUrl: string | undefined,
  uid: string,
): Promise<string | null> {
  const sql = connect(databaseUrl);
  // public.is_admin() also counts the admin Role set in Neon Console, so a
  // row that says 'viewer' (or no row) can still come back 'admin'.
  const rows = (await sql`
    select
      (select role from public.admins where user_id = ${uid.trim()} limit 1) as role,
      public.is_admin(${uid.trim()}) as is_admin
  `) as Array<{ role?: string | null; is_admin?: boolean }>;
  if (rows[0]?.is_admin) return 'admin';
  return rows[0]?.role ?? null;
}
