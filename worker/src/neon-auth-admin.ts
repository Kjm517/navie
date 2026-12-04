/**
 * Neon Auth admin helpers (Worker only — these hold control-plane credentials).
 *
 * Replaces the GoTrue Admin API calls that used to live in `supabase-admin.ts`.
 * Three things are structurally different and worth knowing before editing:
 *
 *  1. **There is no service-role JWT to mint.** Supabase let the Worker forge
 *     an HS256 `role: service_role` token from the project's JWT secret.
 *     Neon's equivalent privilege is a *control-plane* API key, which can
 *     manage the entire project, not just its users. It never goes near the
 *     client, and it is not interchangeable with a user token.
 *  2. **Creating a staff account uses the public sign-up route**, not an admin
 *     route. Neon documents `POST {auth_base}/sign-up/email`; it does not
 *     document a Better Auth `admin` plugin on the managed instance. Calling
 *     the documented route from the Worker is the path that will not break.
 *  3. **Searching users reads `neon_auth`** over SQL as the branch owner. The
 *     Data API only exposes `public`, and identity lives in a schema the auth
 *     service owns.
 *
 * UNVERIFIED (Phase 0 spike, see docs/neon-migration.md): the request and
 * response shapes of the management API `/auth/users` endpoints. Neon's docs
 * name the path and methods but not the payloads. Everything here reads the
 * response defensively and surfaces the raw body on failure rather than
 * guessing.
 */

import { normalizeAuthBaseUrl } from './auth';
import { queryAuthUsers } from './neon-sql';

export interface NeonAuthAdminEnv {
  /** Managed Better Auth base URL. */
  NEON_AUTH_BASE_URL: string;
  /** Neon project id, e.g. `quiet-forest-12345678`. */
  NEON_PROJECT_ID?: string;
  /** Branch the auth instance is enabled on, e.g. `br-…`. */
  NEON_BRANCH_ID?: string;
  /** Neon API key — control plane. Secret only, never a var. */
  NEON_API_KEY?: string;
  /** Postgres connection string for owner-level reads. Secret only. */
  NEON_DATABASE_URL?: string;
}

const NEON_API_ROOT = 'https://console.neon.tech/api/v2';

/**
 * The Neon compute endpoint id a connection string points at: the first
 * label of its host, without the `-pooler` suffix the pooled form adds
 * (`ep-cool-darkness-123456-pooler.us-east-2.aws.neon.tech` ->
 * `ep-cool-darkness-123456`). Null when the URL is not a Neon one.
 */
export function endpointIdFromDatabaseUrl(databaseUrl: string | undefined): string | null {
  let host: string;
  try {
    host = new URL((databaseUrl ?? '').trim()).hostname;
  } catch {
    return null;
  }
  const label = host.split('.')[0] ?? '';
  if (!label.startsWith('ep-')) return null;
  return label.replace(/-pooler$/, '');
}

const verifiedOwnerBranches = new Set<string>();

/**
 * Confirms NEON_DATABASE_URL points at a compute endpoint of NEON_BRANCH_ID.
 *
 * Account deletion removes the identity through the management API (which
 * names a branch) and the rows through the owner connection (which names an
 * endpoint). Configured against different branches, the identity went from
 * the live branch while the purge ran -- and succeeded, finding nothing --
 * on another, and the live notes stayed. Checking the login's absence on the
 * owner connection could not catch that either: a branch that never had the
 * login reports it absent. The endpoint list is the one place both settings
 * meet. Remembered per isolate once confirmed.
 */
export async function verifyOwnerConnectionBranch(
  env: NeonAuthAdminEnv,
): Promise<{ ok: true } | { ok: false; error: string }> {
  const project = sanitizeSecret(env.NEON_PROJECT_ID);
  const branch = sanitizeSecret(env.NEON_BRANCH_ID);
  const endpointId = endpointIdFromDatabaseUrl(env.NEON_DATABASE_URL);
  const cacheKey = `${project}|${branch}|${endpointId}`;
  if (verifiedOwnerBranches.has(cacheKey)) return { ok: true };
  if (!endpointId) {
    return {
      ok: false,
      error:
        'NEON_DATABASE_URL is not a Neon connection string, so it cannot be matched to NEON_BRANCH_ID. Nothing was deleted.',
    };
  }
  let ids: string[];
  try {
    const res = await fetch(
      `${NEON_API_ROOT}/projects/${encodeURIComponent(project)}/branches/${encodeURIComponent(branch)}/endpoints`,
      { headers: managementHeaders(env) },
    );
    if (!res.ok) {
      return {
        ok: false,
        error: `Could not list NEON_BRANCH_ID's endpoints (${res.status}) to confirm NEON_DATABASE_URL points at it. Nothing was deleted.`,
      };
    }
    const body = (await res.json()) as { endpoints?: Array<{ id?: string }> };
    ids = (body.endpoints ?? []).map((e) => e.id ?? '');
  } catch (e) {
    return {
      ok: false,
      error: `Could not reach the Neon API to confirm the database branch: ${(e as Error).message}. Nothing was deleted.`,
    };
  }
  if (!ids.includes(endpointId)) {
    return {
      ok: false,
      error: `NEON_DATABASE_URL points at endpoint ${endpointId}, which is not on NEON_BRANCH_ID. Deleting would remove the login from one branch and the data from another. Nothing was deleted.`,
    };
  }
  verifiedOwnerBranches.add(cacheKey);
  return { ok: true };
}

/** Strip quotes / `Bearer ` that make wrangler secrets look like invalid keys. */
export function sanitizeSecret(raw: string | undefined): string {
  return (raw ?? '')
    .trim()
    .replace(/^Bearer\s+/i, '')
    .replace(/^["']|["']$/g, '')
    .trim();
}

function authUsersUrl(env: NeonAuthAdminEnv, suffix = ''): string {
  const project = sanitizeSecret(env.NEON_PROJECT_ID);
  const branch = sanitizeSecret(env.NEON_BRANCH_ID);
  if (!project || !branch) {
    throw new Error(
      'NEON_PROJECT_ID and NEON_BRANCH_ID must be set to manage auth users.',
    );
  }
  return `${NEON_API_ROOT}/projects/${encodeURIComponent(project)}/branches/${encodeURIComponent(branch)}/auth/users${suffix}`;
}

function managementHeaders(env: NeonAuthAdminEnv): HeadersInit {
  const key = sanitizeSecret(env.NEON_API_KEY);
  if (!key) {
    throw new Error(
      'NEON_API_KEY is not configured. Run: wrangler secret put NEON_API_KEY',
    );
  }
  return {
    Authorization: `Bearer ${key}`,
    Accept: 'application/json',
    'Content-Type': 'application/json',
  };
}

/** True when this Worker is configured to manage auth users at all. */
export function canManageAuthUsers(env: NeonAuthAdminEnv): boolean {
  return (
    sanitizeSecret(env.NEON_API_KEY).length > 0 &&
    sanitizeSecret(env.NEON_PROJECT_ID).length > 0 &&
    sanitizeSecret(env.NEON_BRANCH_ID).length > 0
  );
}

// ---- Create ----------------------------------------------------------------

/**
 * Creates a staff account through Managed Better Auth's documented sign-up
 * route, and returns the new user's id.
 *
 * Runs server-side, so the session cookie the route hands back is simply
 * dropped — we want the identity, not a session.
 */
export async function createNeonUser(
  env: NeonAuthAdminEnv,
  params: { email: string; password: string; name?: string },
): Promise<{ id: string; email: string }> {
  const base = normalizeAuthBaseUrl(env.NEON_AUTH_BASE_URL);
  if (!base) throw new Error('NEON_AUTH_BASE_URL is not configured.');

  const email = params.email.trim().toLowerCase();
  const password = params.password;
  if (!email || !password) throw new Error('email and password are required.');
  if (password.length < 8) {
    // Better Auth's default minimum is 8, where GoTrue's was 6.
    throw new Error('Password must be at least 8 characters.');
  }

  const res = await fetch(`${base}/sign-up/email`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
    body: JSON.stringify({
      email,
      password,
      name: params.name?.trim() || email,
    }),
  });

  const body = (await res.json().catch(() => ({}))) as {
    user?: { id?: string; email?: string };
    id?: string;
    email?: string;
    message?: string;
    error?: { message?: string } | string;
  };

  if (!res.ok) {
    throw new Error(messageFrom(body, `Neon Auth sign-up failed (${res.status}).`));
  }

  const id = body.user?.id ?? body.id;
  if (!id) throw new Error('Neon Auth did not return a user id.');
  return { id, email: body.user?.email ?? body.email ?? email };
}

// ---- Update ----------------------------------------------------------------

/**
 * Best-effort display-name update on the identity record.
 *
 * The admin console's own copy of the profile lives in R2 and is already
 * saved by the time this runs, so a failure here is logged by the caller and
 * not surfaced to the operator.
 */
export async function updateNeonUserProfile(
  env: NeonAuthAdminEnv,
  uid: string,
  params: { displayName?: string | null },
): Promise<void> {
  if (!canManageAuthUsers(env)) return;

  const name = params.displayName?.trim();
  const res = await fetch(authUsersUrl(env, `/${encodeURIComponent(uid)}`), {
    method: 'PUT',
    headers: managementHeaders(env),
    body: JSON.stringify({ name: name && name.length > 0 ? name : null }),
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`Neon Auth update user failed (${res.status}): ${text}`);
  }
}

// ---- Delete ----------------------------------------------------------------

/**
 * Deletes the identity. The caller is responsible for the user's rows in
 * `public` — see `purgeUserData` in `neon-sql.ts` and the "Deleting a user"
 * note in `neon/schema.sql`.
 */
export async function deleteNeonUser(
  env: NeonAuthAdminEnv,
  uid: string,
): Promise<{ deleted: boolean; error?: string }> {
  if (!canManageAuthUsers(env)) {
    return {
      deleted: false,
      error:
        'Set NEON_API_KEY, NEON_PROJECT_ID and NEON_BRANCH_ID on the worker so Auth logins can be deleted.',
    };
  }

  const res = await fetch(authUsersUrl(env, `/${encodeURIComponent(uid)}`), {
    method: 'DELETE',
    headers: managementHeaders(env),
  });
  if (res.status === 404) return { deleted: false };
  if (!res.ok) {
    const text = await res.text();
    return {
      deleted: false,
      error: `Neon Auth delete user failed (${res.status}): ${text}`,
    };
  }
  return { deleted: true };
}

// ---- Search ----------------------------------------------------------------

export interface AuthUserHit {
  id: string;
  email?: string;
  displayName?: string;
}

/**
 * Lists identities matching [query] (email, name, or uid substring).
 *
 * Supabase did this by paging the GoTrue admin list endpoint 200 users at a
 * time and filtering in the Worker — five round trips to answer one search
 * box. Here it is a single indexed `ilike` against `neon_auth`, which is both
 * faster and actually complete past the first thousand accounts.
 */
export async function searchAuthUsers(
  env: NeonAuthAdminEnv,
  query: string,
): Promise<AuthUserHit[]> {
  const q = query.trim();
  if (!q) return [];
  return queryAuthUsers(env.NEON_DATABASE_URL, q, 50);
}

function messageFrom(
  body: { message?: string; error?: { message?: string } | string },
  fallback: string,
): string {
  if (typeof body.error === 'string' && body.error) return body.error;
  if (body.error && typeof body.error === 'object' && body.error.message) {
    return body.error.message;
  }
  return body.message ?? fallback;
}
