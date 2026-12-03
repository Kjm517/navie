import { afterEach, describe, expect, it, vi } from 'vitest';

import {
  consumeCode,
  isAllowedRedirect,
  issueCode,
  looksLikeJwt,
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
    expect(isAllowedRedirect('notably://authfoo/x', env(list))).toBe(false);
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

  async put(key: string, value: string): Promise<void> {
    this.store.set(key, value);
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

  it('round-trips the session and challenge', async () => {
    const b = bucket();
    const challenge = await sha256Base64Url(verifier);
    const code = await issueCode(b, 'sess_123', challenge);

    const claims = await consumeCode(b, code);
    expect(claims?.st).toBe('sess_123');
    expect(claims?.ch).toBe(challenge);
  });

  it('never puts the session token in the code itself', async () => {
    // The whole point of this round. An observer of the callback URL must
    // learn nothing from it.
    const code = await issueCode(bucket(), 'sess_secret_value', 'ch');
    expect(code).not.toContain('sess_secret_value');
    expect(() => atob(code.replace(/-/g, '+').replace(/_/g, '/'))).not.toThrow();
    const decoded = atob(code.replace(/-/g, '+').replace(/_/g, '/'));
    expect(decoded).not.toContain('sess_secret_value');
  });

  it('stores nothing a bucket reader could replay', async () => {
    const b = new FakeBucket();
    const code = await issueCode(
      b as unknown as R2Bucket,
      'sess_readable_secret',
      await sha256Base64Url(verifier),
    );

    expect(b.store.size).toBe(1);
    const [[key, value]] = [...b.store.entries()];
    // Neither the token nor the challenge is readable at rest...
    expect(value).not.toContain('sess_readable_secret');
    expect(atobLoose(value)).not.toContain('sess_readable_secret');
    // ...and the object name does not give away the code that unlocks it.
    expect(key.startsWith('auth/codes/')).toBe(true);
    expect(key).not.toContain(code);
  });

  it('cannot be redeemed twice', async () => {
    const b = bucket();
    const code = await issueCode(b, 'sess_123', 'ch');
    expect(await consumeCode(b, code)).not.toBeNull();
    expect(await consumeCode(b, code)).toBeNull();
  });

  it('burns the code even when the caller cannot prove the verifier', async () => {
    const b = bucket();
    const code = await issueCode(b, 'sess_123', await sha256Base64Url(verifier));
    await consumeCode(b, code);
    // A wrong verifier still costs the attacker the code.
    expect(await consumeCode(b, code)).toBeNull();
  });

  it('rejects an unknown code', async () => {
    expect(await consumeCode(bucket(), 'A'.repeat(32))).toBeNull();
  });

  it('refuses an id that could escape the key prefix', async () => {
    const b = bucket();
    expect(await consumeCode(b, '../../config/users-index.json')).toBeNull();
    expect(await consumeCode(b, 'short')).toBeNull();
    expect(await consumeCode(b, '')).toBeNull();
  });

  it('carries a two-minute expiry', async () => {
    const b = bucket();
    const code = await issueCode(b, 'sess_123', 'ch');
    const claims = await consumeCode(b, code);
    expect(claims!.exp - Math.floor(Date.now() / 1000)).toBeLessThanOrEqual(120);
    expect(claims!.exp).toBeGreaterThan(Math.floor(Date.now() / 1000));
  });

  it('binds to exactly one verifier', async () => {
    const challenge = await sha256Base64Url(verifier);
    expect(await sha256Base64Url('another-verifier')).not.toBe(challenge);
    expect(await sha256Base64Url(verifier)).toBe(challenge);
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
