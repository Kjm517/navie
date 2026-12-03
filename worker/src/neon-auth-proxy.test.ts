import { describe, expect, it } from 'vitest';

import { isAllowedRedirect, looksLikeJwt } from './neon-auth-proxy';

const env = (list: string) => ({
  NEON_AUTH_BASE_URL: 'https://x.neonauth.example/db/auth',
  AUTH_REDIRECT_ALLOWLIST: list,
});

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
    expect(
      isAllowedRedirect('notably://auth/callback', {
        NEON_AUTH_BASE_URL: '',
      }),
    ).toBe(false);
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
