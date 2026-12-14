/**
 * `public.admins` via the Neon Data API (PostgREST-compatible).
 *
 * Differences from the Supabase version this replaces:
 *
 *  - **No `apikey` header.** Supabase needed the anon key alongside the user's
 *    JWT; Neon's Data API authenticates on the Bearer token alone.
 *  - **No service-role fallback.** There is no such role on Neon. When there
 *    is no caller token to act on behalf of, we read as the branch owner over
 *    SQL instead (`adminRoleAsOwner`), which is a different credential with
 *    different blast radius — so it is only used for the read-only check, and
 *    never to satisfy a write the caller could not make themselves.
 *  - **`admin_delete_auth_user` is gone.** Identity lives in a schema SQL does
 *    not own. See `deleteAuthUserAndData`.
 */

import { adminRoleAsOwner, findAuthUserById, purgeUserData } from './neon-sql';
import { deleteNeonUser, type NeonAuthAdminEnv } from './neon-auth-admin';

export interface AdminsDbEnv {
  /** Neon Data API base URL for the branch (PostgREST root). */
  NEON_DATA_API_URL?: string;
  /** Owner connection string — read-only fallback for the admin check. */
  NEON_DATABASE_URL?: string;
}

export interface AdminRow {
  user_id: string;
  email?: string | null;
  role: string;
  created_at: string;
  created_by?: string | null;
}

function restBase(env: AdminsDbEnv): string {
  const base = (env.NEON_DATA_API_URL ?? '').trim().replace(/\/+$/, '');
  if (!base) {
    throw new Error('NEON_DATA_API_URL is not configured for admins lookups.');
  }
  return base;
}

function restHeaders(userAccessToken: string): HeadersInit {
  return {
    Authorization: `Bearer ${userAccessToken}`,
    Accept: 'application/json',
    'Content-Type': 'application/json',
  };
}

function requireToken(userAccessToken: string | undefined): string {
  const token = userAccessToken?.trim();
  if (!token) {
    throw new Error('A caller access token is required for this operation.');
  }
  return token;
}

export async function getAdminRole(
  env: AdminsDbEnv,
  uid: string,
  userAccessToken?: string,
): Promise<string | null> {
  const token = userAccessToken?.trim();

  // Without a caller token there is nobody to act as, so read as owner. This
  // is the only path here that does; it returns a role and changes nothing.
  if (!token) return adminRoleAsOwner(env.NEON_DATABASE_URL, uid);

  const url = `${restBase(env)}/admins?user_id=eq.${encodeURIComponent(uid)}&select=user_id,role`;
  const res = await fetch(url, { headers: restHeaders(token) });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`admins lookup failed (${res.status}): ${text}`);
  }
  const rows = (await res.json()) as Array<{ user_id: string; role?: string }>;
  const role = rows[0]?.role ?? (rows.length > 0 ? 'admin' : null);
  if (role === 'admin') return role;

  // No admin row, but the Role in Neon Console may still make this person an
  // admin. public.is_admin() is the one place that rule lives (neon/schema.sql).
  // The uid is passed explicitly: left out, the function would check whoever
  // owns the token, not [uid].
  const rpc = await fetch(`${restBase(env)}/rpc/is_admin`, {
    method: 'POST',
    headers: restHeaders(token),
    body: JSON.stringify({ uid }),
  });
  if (!rpc.ok) {
    const text = await rpc.text();
    throw new Error(`is_admin check failed (${rpc.status}): ${text}`);
  }
  return (await rpc.json()) === true ? 'admin' : role;
}

export async function isUserAdmin(
  env: AdminsDbEnv,
  uid: string,
  userAccessToken?: string,
): Promise<boolean> {
  return (await getAdminRole(env, uid, userAccessToken)) === 'admin';
}

export async function listAdmins(
  env: AdminsDbEnv,
  userAccessToken?: string,
): Promise<AdminRow[]> {
  const token = requireToken(userAccessToken);
  const url = `${restBase(env)}/admins?select=*&order=created_at.asc`;
  const res = await fetch(url, { headers: restHeaders(token) });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`admins list failed (${res.status}): ${text}`);
  }
  return (await res.json()) as AdminRow[];
}

export async function upsertAdmin(
  env: AdminsDbEnv,
  row: {
    user_id: string;
    email?: string;
    role?: string;
    created_by?: string;
  },
  userAccessToken?: string,
): Promise<AdminRow> {
  const token = requireToken(userAccessToken);
  const url = `${restBase(env)}/admins?on_conflict=user_id`;
  const res = await fetch(url, {
    method: 'POST',
    headers: {
      ...restHeaders(token),
      Prefer: 'resolution=merge-duplicates,return=representation',
    },
    body: JSON.stringify({
      user_id: row.user_id,
      email: row.email ?? null,
      role: row.role ?? 'admin',
      created_by: row.created_by ?? null,
    }),
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`admins upsert failed (${res.status}): ${text}`);
  }
  const rows = (await res.json()) as AdminRow[];
  if (!rows[0]) throw new Error('admins upsert returned no row.');
  return rows[0];
}

export async function deleteAdmin(
  env: AdminsDbEnv,
  uid: string,
  userAccessToken?: string,
): Promise<boolean> {
  const token = requireToken(userAccessToken);
  const url = `${restBase(env)}/admins?user_id=eq.${encodeURIComponent(uid)}`;
  const res = await fetch(url, {
    method: 'DELETE',
    headers: { ...restHeaders(token), Prefer: 'return=representation' },
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`admins delete failed (${res.status}): ${text}`);
  }
  const rows = (await res.json()) as AdminRow[];
  return rows.length > 0;
}

/**
 * Deletes a user's identity, then their rows.
 *
 * Supabase did this in one `security definer` function that ran
 * `delete from auth.users` and let foreign keys cascade. Neither half of that
 * is available here: identity is in a schema we do not own, and we deliberately
 * put no foreign keys into it.
 *
 * Identity goes first. If the order were reversed, a failure in the middle
 * would leave an account that can still sign in but whose notes are gone —
 * which looks to the user like data loss rather than a deletion that didn't
 * finish. This way the worst case is an orphaned set of rows, invisible to
 * everyone and cleanable by re-running the delete.
 */
export async function deleteAuthUserAndData(
  env: AdminsDbEnv & NeonAuthAdminEnv,
  targetUid: string,
): Promise<{
  /** Both halves done. */
  deleted: boolean;
  /** The identity specifically — true even when the row purge then failed. */
  identityDeleted: boolean;
  /**
   * Known to still be able to sign in: the delete was refused, or the login
   * is still in `neon_auth` and the auth API never claimed to delete it.
   * False when unknown.
   */
  loginStillExists?: boolean;
  error?: string;
}> {
  const identity = await deleteNeonUser(env, targetUid);
  if (!identity.deleted && identity.error) {
    return {
      deleted: false,
      identityDeleted: false,
      loginStillExists: true,
      error: identity.error,
    };
  }

  // No error and not deleted means the management API answered 404. On a
  // retry after a half-done deletion that is the expected answer, and
  // treating it as failure left the console reporting "the login was not
  // deleted" about a login that is gone. But a 404 also comes back for a
  // wrong project or branch id, so it is confirmed against `neon_auth`
  // before the rows are purged and the marker cleared on its word.
  // Checked after a successful delete as well. The management API and the
  // owner connection are configured separately (NEON_BRANCH_ID vs
  // NEON_DATABASE_URL); pointed at different branches, the identity goes
  // from one while the purge runs -- and succeeds, finding nothing -- on the
  // other, and the account's notes stay on the live branch with the marker
  // cleared. If the login is still visible to the owner connection, the two
  // disagree, and nothing is purged on that connection's word.
  {
    let stillThere: boolean;
    try {
      stillThere =
        (await findAuthUserById(env.NEON_DATABASE_URL, targetUid)) !== null;
    } catch (e) {
      const message = e instanceof Error ? e.message : String(e);
      return {
        deleted: false,
        identityDeleted: identity.deleted,
        error: identity.deleted
          ? `Login deleted, but its absence could not be confirmed in the database: ${message}`
          : `The auth API reported no such login, and that could not be confirmed: ${message}`,
      };
    }
    if (stillThere) {
      return {
        deleted: false,
        identityDeleted: identity.deleted,
        loginStillExists: !identity.deleted,
        error: identity.deleted
          ? 'The auth API deleted the login, but it is still in neon_auth on NEON_DATABASE_URL. The two point at different branches: check NEON_BRANCH_ID against NEON_DATABASE_URL.'
          : 'The auth API reported no such login, but it is still in neon_auth. Check NEON_PROJECT_ID and NEON_BRANCH_ID.',
      };
    }
  }
  const identityGone = true;

  try {
    await purgeUserData(env.NEON_DATABASE_URL, targetUid);
  } catch (e) {
    const message = e instanceof Error ? e.message : String(e);
    return {
      deleted: false,
      identityDeleted: identityGone,
      error: `Identity removed, but clearing their rows failed: ${message}`,
    };
  }
  return { deleted: identityGone, identityDeleted: identityGone };
}
