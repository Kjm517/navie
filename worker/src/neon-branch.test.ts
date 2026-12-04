import { afterEach, describe, expect, it, vi } from 'vitest';

import {
  endpointIdFromDatabaseUrl,
  verifyOwnerConnectionBranch,
} from './neon-auth-admin';

const env = (databaseUrl: string, branch = 'br-live') => ({
  NEON_AUTH_BASE_URL: 'https://auth.example',
  NEON_PROJECT_ID: 'proj',
  NEON_BRANCH_ID: branch,
  NEON_API_KEY: 'key',
  NEON_DATABASE_URL: databaseUrl,
});

describe('endpointIdFromDatabaseUrl', () => {
  it('reads the endpoint from direct and pooled hosts alike', () => {
    expect(
      endpointIdFromDatabaseUrl(
        'postgresql://u:p@ep-cool-darkness-123456.us-east-2.aws.neon.tech/db',
      ),
    ).toBe('ep-cool-darkness-123456');
    expect(
      endpointIdFromDatabaseUrl(
        'postgresql://u:p@ep-cool-darkness-123456-pooler.us-east-2.aws.neon.tech/db?sslmode=require',
      ),
    ).toBe('ep-cool-darkness-123456');
  });

  it('is null for anything that is not a Neon endpoint', () => {
    expect(endpointIdFromDatabaseUrl('postgresql://u:p@localhost/db')).toBeNull();
    expect(endpointIdFromDatabaseUrl('not a url')).toBeNull();
    expect(endpointIdFromDatabaseUrl(undefined)).toBeNull();
  });
});

/**
 * Identity and rows are deleted through two separately configured targets.
 * Pointed at different branches, the purge succeeded on a branch that never
 * had the account while its notes stayed on the live one.
 */
describe('verifyOwnerConnectionBranch', () => {
  afterEach(() => vi.unstubAllGlobals());

  const endpoints = (ids: string[]) =>
    vi.fn(async () => new Response(JSON.stringify({ endpoints: ids.map((id) => ({ id })) })));

  it('passes when the owner connection is an endpoint of the branch', async () => {
    vi.stubGlobal('fetch', endpoints(['ep-live-1']));
    const result = await verifyOwnerConnectionBranch(
      env('postgresql://u:p@ep-live-1-pooler.region.aws.neon.tech/db'),
    );
    expect(result.ok).toBe(true);
  });

  it('refuses when it points at another branch', async () => {
    vi.stubGlobal('fetch', endpoints(['ep-live-2']));
    const result = await verifyOwnerConnectionBranch(
      env('postgresql://u:p@ep-other-9.region.aws.neon.tech/db', 'br-mismatch'),
    );
    expect(result.ok).toBe(false);
    if (!result.ok) expect(result.error).toContain('ep-other-9');
  });

  it('refuses when the branch cannot be checked', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response('', { status: 500 })));
    const result = await verifyOwnerConnectionBranch(
      env('postgresql://u:p@ep-live-3.region.aws.neon.tech/db', 'br-down'),
    );
    expect(result.ok).toBe(false);
  });
});
