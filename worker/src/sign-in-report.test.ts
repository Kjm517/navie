import { afterEach, describe, expect, it, vi } from 'vitest';

import { handleUserTelemetry } from './user-telemetry';

/**
 * These cover POST /user/sign-in-report, which is the only route in the Worker
 * that accepts a write without a token. It has to: it exists for people who
 * cannot sign in. So the things worth locking down are that it cannot be used
 * to forge an identity, cannot be used as free storage, and cannot be hammered.
 */
function bucket() {
  const store = new Map<string, string>();
  return {
    store,
    async get(key: string) {
      const v = store.get(key);
      return v == null ? null : { text: async () => v };
    },
    async put(key: string, value: unknown) {
      store.set(key, typeof value === 'string' ? value : '[binary]');
    },
  } as unknown as R2Bucket & { store: Map<string, string> };
}

function env(overrides: Record<string, unknown> = {}) {
  return {
    BUCKET: bucket(),
    SUPABASE_URL: 'https://proj.supabase.co',
    ...overrides,
  } as never;
}

function post(body: unknown, ip = '1.2.3.4') {
  return new Request('https://w.dev/user/sign-in-report', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'cf-connecting-ip': ip },
    body: JSON.stringify(body),
  });
}

const url = new URL('https://w.dev/user/sign-in-report');

afterEach(() => vi.restoreAllMocks());

describe('sign-in report (no token)', () => {
  it('accepts a report from someone who is not signed in', async () => {
    const e = env();
    const res = await handleUserTelemetry(
      post({ description: 'Says network error every time', device: 'Web' }),
      e,
      url,
    );
    expect(res.status).toBe(200);
  });

  it('requires a description, so the store cannot fill with empty rows', async () => {
    const res = await handleUserTelemetry(post({ description: '   ' }), env(), url);
    expect(res.status).toBe(400);
  });

  it('survives a malformed body instead of throwing', async () => {
    const req = new Request('https://w.dev/user/sign-in-report', {
      method: 'POST',
      headers: { 'cf-connecting-ip': '1.2.3.4' },
      body: 'not json',
    });
    const res = await handleUserTelemetry(req, env(), url);
    expect(res.status).toBe(400);
  });

  it('never trusts the sender as an identity', async () => {
    const e = env();
    await handleUserTelemetry(
      post({ description: 'help', email: 'admin@navienotes.com' }),
      e,
      url,
    );
    const written = [...(e as unknown as { BUCKET: { store: Map<string, string> } })
      .BUCKET.store.values()].join('\n');
    // Filed against a marker uid, not the address they typed, and the address
    // is labelled unverified wherever it is shown.
    expect(written).toContain('signed-out');
    expect(written).toContain('not verified');
  });

  it('caps a very long description rather than storing all of it', async () => {
    const e = env();
    await handleUserTelemetry(
      post({ description: 'x'.repeat(50_000) }),
      e,
      url,
    );
    const written = [...(e as unknown as { BUCKET: { store: Map<string, string> } })
      .BUCKET.store.values()].join('\n');
    expect(written.length).toBeLessThan(20_000);
  });

  it('refuses once the per-IP limit says no', async () => {
    const e = env({
      SIGN_IN_REPORT_LIMIT: { limit: async () => ({ success: false }) },
    });
    const res = await handleUserTelemetry(post({ description: 'spam' }), e, url);
    expect(res.status).toBe(429);
    expect((e as unknown as { BUCKET: { store: Map<string, string> } })
      .BUCKET.store.size).toBe(0);
  });

  it('still accepts reports when the limiter itself is broken', async () => {
    const e = env({
      SIGN_IN_REPORT_LIMIT: {
        limit: async () => {
          throw new Error('limiter down');
        },
      },
    });
    const res = await handleUserTelemetry(post({ description: 'help' }), e, url);
    // A failing limiter must not silence real reports.
    expect(res.status).toBe(200);
  });
});
