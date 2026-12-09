import { afterEach, describe, expect, it, vi } from 'vitest';

import { getAdminRole } from './admins-db';

const env = { NEON_DATA_API_URL: 'https://data.example/rest/v1' };
const UID = 'user-1';

type Call = { url: string; method: string; body: string | null };

/** Answers the admins lookup with [rows] and rpc/is_admin with [isAdmin]. */
function stubDataApi(rows: unknown[], isAdmin: unknown, rpcStatus = 200): Call[] {
  const calls: Call[] = [];
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: string, init?: RequestInit) => {
      calls.push({
        url: String(input),
        method: init?.method ?? 'GET',
        body: (init?.body as string | undefined) ?? null,
      });
      if (String(input).includes('/rpc/is_admin')) {
        return new Response(JSON.stringify(isAdmin), { status: rpcStatus });
      }
      return new Response(JSON.stringify(rows), { status: 200 });
    }),
  );
  return calls;
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe('getAdminRole with a caller token', () => {
  it('an admin row is enough, without asking is_admin', async () => {
    const calls = stubDataApi([{ user_id: UID, role: 'admin' }], false);
    expect(await getAdminRole(env, UID, 'tok')).toBe('admin');
    expect(calls.some((c) => c.url.includes('/rpc/'))).toBe(false);
  });

  it('a viewer row becomes admin when Neon Console says admin', async () => {
    const calls = stubDataApi([{ user_id: UID, role: 'viewer' }], true);
    expect(await getAdminRole(env, UID, 'tok')).toBe('admin');
    const rpc = calls.find((c) => c.url.endsWith('/rpc/is_admin'))!;
    expect(rpc.method).toBe('POST');
    // The uid is named: left out, is_admin() would check the token's owner.
    expect(JSON.parse(rpc.body!)).toEqual({ uid: UID });
  });

  it('a viewer stays a viewer when Neon Console does not say admin', async () => {
    stubDataApi([{ user_id: UID, role: 'viewer' }], false);
    expect(await getAdminRole(env, UID, 'tok')).toBe('viewer');
  });

  it('no row but a Neon admin role is admin', async () => {
    stubDataApi([], true);
    expect(await getAdminRole(env, UID, 'tok')).toBe('admin');
  });

  it('no row and no Neon role is nobody', async () => {
    stubDataApi([], false);
    expect(await getAdminRole(env, UID, 'tok')).toBeNull();
  });

  it('a failing is_admin check is an error, not a quiet "no"', async () => {
    stubDataApi([], false, 500);
    await expect(getAdminRole(env, UID, 'tok')).rejects.toThrow(/is_admin check failed/);
  });
});
