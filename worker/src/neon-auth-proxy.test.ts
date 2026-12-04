import { afterEach, describe, expect, it, vi } from 'vitest';

import {
  claimOnce,
  isAllowedRedirect,
  issueCode,
  looksLikeJwt,
  redeemCode,
  resetPage,
  resetSubmit,
  resolveJwt,
  sha256Base64Url,
} from './neon-auth-proxy';

const env = (list: string) => ({ AUTH_REDIRECT_ALLOWLIST: list });

/**
 * `/auth/google/finish` puts a live session token in the fragment of whatever
 * this function approves, so it is the control that stops this Worker being a
 * token-exfiltration endpoint. It used to be `redirect.startsWith(prefix)`;
 * both bypasses below are why it is not.
 */
describe('isAllowedRedirect', () => {
  const list = 'notably://auth,http://localhost,https://notably.app';

  it('accepts the mobile scheme', () => {
    expect(isAllowedRedirect('notably://auth/callback', env(list))).toBe(true);
  });

  it('accepts any port on an entry that names none', () => {
    expect(isAllowedRedirect('http://localhost:5000/', env(list))).toBe(true);
    expect(isAllowedRedirect('http://localhost:8080/x', env(list))).toBe(true);
  });

  it('rejects userinfo smuggling the real host past a prefix match', () => {
    // Browser host is attacker.example; the string starts with
    // "http://localhost:".
    expect(
      isAllowedRedirect('http://localhost:pw@attacker.example/', env(list)),
    ).toBe(false);
  });

  it('rejects a suffixed host', () => {
    expect(
      isAllowedRedirect('https://notably.app.attacker.example/', env(list)),
    ).toBe(false);
  });

  it('matches a path prefix segment-wise', () => {
    // Same scheme and host throughout, so only the path guard decides. The
    // previous case changed the host, and passed with the guard removed.
    const paths = env('https://notably.app/auth');
    expect(isAllowedRedirect('https://notably.app/auth', paths)).toBe(true);
    expect(isAllowedRedirect('https://notably.app/auth/callback', paths)).toBe(true);
    expect(isAllowedRedirect('https://notably.app/authfoo', paths)).toBe(false);
    expect(isAllowedRedirect('https://notably.app/', paths)).toBe(false);
  });

  it('enforces a port the entry names, even the default one', () => {
    const named = env('https://notably.app:443');
    expect(isAllowedRedirect('https://notably.app/cb', named)).toBe(true);
    expect(isAllowedRedirect('https://notably.app:443/cb', named)).toBe(true);
    expect(isAllowedRedirect('https://notably.app:8443/cb', named)).toBe(false);
  });

  it('keeps a port-less entry as a wildcard for local dev', () => {
    expect(isAllowedRedirect('http://localhost:5173/', env('http://localhost'))).toBe(true);
  });

  it('rejects a different scheme on an allowed host', () => {
    expect(isAllowedRedirect('http://notably.app/', env(list))).toBe(false);
  });

  it('denies everything when the allowlist is empty or unset', () => {
    expect(isAllowedRedirect('notably://auth/callback', env(''))).toBe(false);
    expect(isAllowedRedirect('notably://auth/callback', {})).toBe(false);
  });

  it('ignores a malformed entry rather than letting it through', () => {
    expect(isAllowedRedirect('https://evil.example/', env('not a url'))).toBe(
      false,
    );
  });

  it('rejects a redirect that is not a URL', () => {
    expect(isAllowedRedirect('/relative', env(list))).toBe(false);
  });
});

/**
 * `session.token` is the OPAQUE session id on some Better Auth setups. Passing
 * it back as `access_token` gave the app a session the Data API rejected on
 * every call, far from the cause.
 */
describe('looksLikeJwt', () => {
  const jwt =
    'eyJhbGciOiJFZERTQSJ9.eyJzdWIiOiJ1XzEifQ.c2lnbmF0dXJl';

  it('accepts a three-segment token with an alg header', () => {
    expect(looksLikeJwt(jwt)).toBe(true);
  });

  it('rejects an opaque session identifier', () => {
    expect(looksLikeJwt('g7Hk2x9QmA0ZbN4pLs6TvE')).toBe(false);
  });

  it('rejects a header with no alg', () => {
    expect(looksLikeJwt('eyJ0eXAiOiJKV1QifQ.eyJzdWIiOiJ4In0.sig')).toBe(false);
  });

  it('rejects a readable header over a corrupt payload', () => {
    expect(looksLikeJwt('eyJhbGciOiJFZERTQSJ9.%%%notbase64.c2ln')).toBe(false);
    // Payload decodes, but to a string rather than a claims object.
    expect(looksLikeJwt('eyJhbGciOiJFZERTQSJ9.Im5vdCBjbGFpbXMi.c2ln')).toBe(false);
  });

  it('rejects empty segments and non-strings', () => {
    expect(looksLikeJwt('a..c')).toBe(false);
    expect(looksLikeJwt('')).toBe(false);
    expect(looksLikeJwt(null)).toBe(false);
    expect(looksLikeJwt(undefined)).toBe(false);
  });
});


/**
 * The callback carries an opaque id and nothing else.
 *
 * Two earlier versions were wrong: first a reusable `session_token` straight
 * in the fragment, then an HMAC-signed JSON payload — which still held the
 * token, because signing proves integrity, not confidentiality. Anyone who
 * saw the URL could decode it. Now the URL carries a random id and the
 * session lives in R2, deleted on redemption.
 */
class FakeBucket {
  readonly store = new Map<string, string>();

  /** Honours `If-None-Match: *` the way R2 does: create-once, else null. */
  async put(
    key: string,
    value: string,
    options?: { onlyIf?: Headers },
  ): Promise<object | null> {
    if (options?.onlyIf?.get('If-None-Match') === '*' && this.store.has(key)) {
      return null;
    }
    this.store.set(key, value);
    return {};
  }

  async get(key: string): Promise<{ text(): Promise<string> } | null> {
    const value = this.store.get(key);
    if (value === undefined) return null;
    return { text: async () => value };
  }

  async delete(key: string): Promise<void> {
    this.store.delete(key);
  }
}

const bucket = () => new FakeBucket() as unknown as R2Bucket;

/** base64url -> latin1, tolerant of anything; for "is it in there" checks. */
const atobLoose = (v: string) => {
  try {
    return atob(v.replace(/-/g, '+').replace(/_/g, '/'));
  } catch {
    return '';
  }
};

describe('one-time OAuth codes', () => {
  const verifier = 'v_abcdefghijklmnopqrstuvwxyz0123456789';
  const issue = async (b: R2Bucket, token = 'sess_123') =>
    issueCode(b, token, await sha256Base64Url(verifier));

  it('round-trips the session and challenge', async () => {
    const b = bucket();
    const code = await issue(b);
    const result = await redeemCode(b, code, verifier);
    expect(result.ok).toBe(true);
    if (result.ok) {
      expect(result.claims.st).toBe('sess_123');
      expect(result.claims.ch).toBe(await sha256Base64Url(verifier));
    }
  });

  it('never puts the session token in the code itself', async () => {
    const code = await issueCode(bucket(), 'sess_secret_value', 'ch');
    expect(code).not.toContain('sess_secret_value');
    expect(atobLoose(code)).not.toContain('sess_secret_value');
  });

  it('stores nothing a bucket reader could replay', async () => {
    const b = new FakeBucket();
    const code = await issue(b as unknown as R2Bucket, 'sess_readable_secret');

    expect(b.store.size).toBe(1);
    const [[key, value]] = [...b.store.entries()];
    expect(value).not.toContain('sess_readable_secret');
    expect(atobLoose(value)).not.toContain('sess_readable_secret');
    expect(key.startsWith('auth/codes/')).toBe(true);
    expect(key).not.toContain(code);
  });

  it('cannot be redeemed twice', async () => {
    const b = bucket();
    const code = await issue(b);
    expect((await redeemCode(b, code, verifier)).ok).toBe(true);
    expect(await redeemCode(b, code, verifier)).toEqual({ ok: false, reason: 'invalid' });
  });

  it('lets exactly one of two concurrent redemptions through', async () => {
    const b = bucket();
    const code = await issue(b);
    const results = await Promise.all([
      redeemCode(b, code, verifier),
      redeemCode(b, code, verifier),
    ]);
    expect(results.filter((r) => r.ok)).toHaveLength(1);
  });

  it('leaves the code for the real app when the proof is wrong', async () => {
    // Someone who saw the code but lacks the verifier must not be able to
    // burn it out from under the device that started the flow.
    const b = bucket();
    const code = await issue(b);
    expect(await redeemCode(b, code, 'not-the-verifier')).toEqual({
      ok: false,
      reason: 'wrong_device',
    });
    expect((await redeemCode(b, code, verifier)).ok).toBe(true);
  });

  it('rejects an unknown code', async () => {
    expect((await redeemCode(bucket(), 'A'.repeat(32), verifier)).ok).toBe(false);
  });

  it('refuses an id that could escape the key prefix', async () => {
    const b = bucket();
    for (const id of ['../../config/users-index.json', 'short', '']) {
      expect(await redeemCode(b, id, verifier)).toEqual({ ok: false, reason: 'invalid' });
    }
  });

  it('carries a two-minute expiry', async () => {
    const b = bucket();
    const code = await issue(b);
    const result = await redeemCode(b, code, verifier);
    if (!result.ok) throw new Error('expected a redemption');
    const now = Math.floor(Date.now() / 1000);
    expect(result.claims.exp - now).toBeLessThanOrEqual(120);
    expect(result.claims.exp).toBeGreaterThan(now);
  });
});

describe('claimOnce', () => {
  it('is true for the first caller only', async () => {
    const b = bucket();
    expect(await claimOnce(b, 'x')).toBe(true);
    expect(await claimOnce(b, 'x')).toBe(false);
    expect(await claimOnce(b, 'y')).toBe(true);
  });
});

/**
 * `null` from get-session is "no session" and becomes a 401 that signs the
 * user out; anything else that is not a session object is Neon misbehaving
 * and must surface as an upstream error the client keeps the session through.
 * Two review rounds in a row found this boundary drawn in the wrong place.
 */
describe('resolveJwt body handling', () => {
  afterEach(() => vi.unstubAllGlobals());

  const answer = (body: string) =>
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response(body, { status: 200 })),
    );

  it('treats literal null as no session', async () => {
    answer('null');
    await expect(resolveJwt('https://auth.test', 'tok')).resolves.toBeNull();
  });

  it.each(['false', '0', '"maintenance"', '[]'])(
    'treats %s as an upstream error, not a sign-out',
    async (body) => {
      answer(body);
      await expect(resolveJwt('https://auth.test', 'tok')).rejects.toThrow(
        /non-object/,
      );
    },
  );

  it('treats an unparseable body as an upstream error', async () => {
    answer('<html>bad gateway</html>');
    await expect(resolveJwt('https://auth.test', 'tok')).rejects.toThrow(
      /unparseable/,
    );
  });
});

/**
 * The reset email used to point at the app's OAuth redirect, where nothing
 * could take a new password. It now lands on this page.
 */
describe('password reset page', () => {
  afterEach(() => vi.unstubAllGlobals());

  const submit = (fields: Record<string, string>) => {
    const body = new URLSearchParams(fields);
    return new Request('https://w.test/auth/reset', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body,
    });
  };

  it('escapes the token into the form', async () => {
    const res = resetPage(new URL('https://w.test/auth/reset?token=a"><script>x</script>'));
    const html = await res.text();
    expect(html).not.toContain('<script>x');
    expect(html).toContain('&quot;&gt;&lt;script&gt;');
    expect(res.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(res.headers.get('Cache-Control')).toBe('no-store');
  });

  it('explains an expired link instead of showing a form', async () => {
    const res = resetPage(new URL('https://w.test/auth/reset?error=INVALID_TOKEN'));
    expect(res.status).toBe(400);
    expect(await res.text()).not.toContain('<form');
  });

  it('refuses mismatched passwords without calling upstream', async () => {
    const fetchSpy = vi.fn();
    vi.stubGlobal('fetch', fetchSpy);
    const res = await resetSubmit(
      submit({ token: 't', password: 'longenough1', confirm: 'different11' }),
      'https://auth.test',
    );
    expect(res.status).toBe(400);
    expect(fetchSpy).not.toHaveBeenCalled();
  });

  it('sends the new password and token to Better Auth', async () => {
    const fetchSpy = vi.fn(async () => new Response('{"status":true}', { status: 200 }));
    vi.stubGlobal('fetch', fetchSpy);
    const res = await resetSubmit(
      submit({ token: 'tok_1', password: 'longenough1', confirm: 'longenough1' }),
      'https://auth.test',
    );
    expect(res.status).toBe(200);
    const [calledUrl, init] = fetchSpy.mock.calls[0] as unknown as [string, RequestInit];
    expect(calledUrl).toBe('https://auth.test/reset-password');
    expect(JSON.parse(String(init.body))).toEqual({ newPassword: 'longenough1', token: 'tok_1' });
  });
});
