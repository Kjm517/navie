/**
 * `/auth/*` — the app's auth surface, proxying Managed Better Auth.
 *
 * ## Why this exists
 *
 * Managed Better Auth hands out an **opaque HttpOnly cookie**
 * (`__Secure-neon-auth.session_token`, `SameSite=None`), while the Neon Data
 * API wants `Authorization: Bearer <jwt>`. Neon documents getting that JWT
 * only through its JavaScript SDK. A Flutter client has no JS, cannot hold a
 * `SameSite=None` cookie jar sanely across web and mobile, and would have to
 * reimplement the OAuth popup/iframe dance.
 *
 * So the cookie stops here. The app speaks a small, boring JSON protocol to
 * this Worker and gets back a plain bearer token it can put straight on a Data
 * API call. Everything undocumented about Neon Auth is now contained in one
 * function — `resolveJwt` — instead of spread through the app.
 *
 * ## Protocol
 *
 *   POST /auth/sign-up        {email, password, name?}  -> Session
 *   POST /auth/sign-in        {email, password}         -> Session
 *   POST /auth/refresh        {session_token}           -> Session
 *   POST /auth/sign-out       {session_token}           -> {ok:true}
 *   POST /auth/password-reset {email, redirect?}        -> {ok:true}
 *   POST /auth/google/start   {redirect, challenge}     -> {url}
 *   POST /auth/exchange       {code, verifier}         -> Session
 *   GET  /auth/google/finish?state=…                    -> 302, tokens in #fragment
 *
 * `Session` is `{access_token, expires_at, session_token, user}`. The app keeps
 * `session_token` (long-lived, opaque) and re-requests `access_token` (short,
 * a JWT) whenever it is close to expiry.
 *
 * ## Stateless on purpose
 *
 * This Worker stores nothing. The app holds the session token and presents it;
 * we replay it to Better Auth as a cookie. No KV, no Durable Object, nothing
 * to expire or migrate.
 */

import { normalizeAuthBaseUrl } from './auth';

export interface AuthProxyEnv {
  NEON_AUTH_BASE_URL: string;
  /**
   * Comma-separated allowlist of redirect prefixes for OAuth returns, e.g.
   * `notably://auth,https://notably.app,http://localhost:`.
   *
   * Load-bearing for security: `/auth/google/finish` sends tokens back in the
   * URL fragment, so an unvalidated `redirect` would turn this route into a
   * token exfiltration endpoint for anyone who can get a user to click a link.
   */
  AUTH_REDIRECT_ALLOWLIST?: string;
  /**
   * Signing key for the one-time OAuth codes minted by
   * `/auth/google/finish` and redeemed by `/auth/exchange`.
   *
   * Without it the Google flow is refused rather than falling back to
   * putting a reusable session token in a URL. `wrangler secret put
   * AUTH_CODE_SECRET`.
   */
  AUTH_CODE_SECRET?: string;
}

/** The cookie Managed Better Auth sets for a session. */
const SESSION_COOKIE = '__Secure-neon-auth.session_token';

/** Non-secure variant, which a localhost/dev instance may use instead. */
const SESSION_COOKIE_DEV = 'neon-auth.session_token';

interface SessionPayload {
  access_token: string;
  expires_at: number;
  session_token: string;
  user: {
    id: string;
    email?: string;
    name?: string;
    image?: string;
    /** ISO 8601. Lets the app tell a first OAuth sign-in from a returning one. */
    created_at?: string;
  };
}

export async function handleAuthProxy(
  request: Request,
  env: AuthProxyEnv,
  url: URL,
): Promise<Response> {
  const base = normalizeAuthBaseUrl(env.NEON_AUTH_BASE_URL);
  if (!base) {
    return json({ error: 'NEON_AUTH_BASE_URL is not configured.' }, 503);
  }

  const route = `${request.method} ${url.pathname}`;
  switch (route) {
    case 'POST /auth/sign-up':
      return signUp(request, base);
    case 'POST /auth/sign-in':
      return signIn(request, base);
    case 'POST /auth/refresh':
      return refresh(request, base);
    case 'POST /auth/sign-out':
      return signOut(request, base);
    case 'POST /auth/password-reset':
      return passwordReset(request, base, env);
    case 'POST /auth/exchange':
      return exchange(request, base, env);
    case 'POST /auth/google/start':
      return googleStart(request, base, env, url);
    case 'GET /auth/google/finish':
      return googleFinish(request, base, env, url);
    default:
      return json({ error: 'Not found' }, 404);
  }
}

// ---- Email + password ------------------------------------------------------

async function signUp(request: Request, base: string): Promise<Response> {
  const body = await readJson(request);
  const email = String(body.email ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');
  const name = String(body.name ?? '').trim();
  if (!email || !password) {
    return json({ error: 'email and password are required.' }, 400);
  }

  const res = await fetch(`${base}/sign-up/email`, {
    method: 'POST',
    headers: jsonHeaders(),
    body: JSON.stringify({ email, password, name: name || email }),
  });
  return sessionFrom(res, base, 'sign-up');
}

async function signIn(request: Request, base: string): Promise<Response> {
  const body = await readJson(request);
  const email = String(body.email ?? '').trim().toLowerCase();
  const password = String(body.password ?? '');
  if (!email || !password) {
    return json({ error: 'email and password are required.' }, 400);
  }

  const res = await fetch(`${base}/sign-in/email`, {
    method: 'POST',
    headers: jsonHeaders(),
    body: JSON.stringify({ email, password }),
  });
  return sessionFrom(res, base, 'sign-in');
}

/**
 * Mints a fresh JWT for a session the app already holds.
 *
 * This is the hot path: a JWT is short-lived and the app calls here whenever
 * one is close to expiry, so it must not require the password again.
 */
async function refresh(request: Request, base: string): Promise<Response> {
  const body = await readJson(request);
  const sessionToken = String(body.session_token ?? '').trim();
  if (!sessionToken) return json({ error: 'session_token is required.' }, 400);

  const resolved = await resolveJwt(base, sessionToken);
  if (!resolved) {
    // Treated as "sign in again", not as a server error: an expired or revoked
    // session is the ordinary reason to land here.
    return json({ error: 'Session is no longer valid.' }, 401);
  }
  return json(withSessionToken(resolved, sessionToken));
}

async function signOut(request: Request, base: string): Promise<Response> {
  const body = await readJson(request);
  const sessionToken = String(body.session_token ?? '').trim();
  if (sessionToken) {
    try {
      await fetch(`${base}/sign-out`, {
        method: 'POST',
        headers: { ...jsonHeaders(), Cookie: cookieHeader(sessionToken) },
        body: '{}',
      });
    } catch (e) {
      // The app drops its local session either way. Failing here would leave
      // the UI stuck looking signed in, which is strictly worse than a
      // server-side session that expires on its own.
      console.error('sign-out upstream failed:', e);
    }
  }
  return json({ ok: true });
}

async function passwordReset(
  request: Request,
  base: string,
  env: AuthProxyEnv,
): Promise<Response> {
  const body = await readJson(request);
  const email = String(body.email ?? '').trim().toLowerCase();
  if (!email) return json({ error: 'email is required.' }, 400);

  const redirect = String(body.redirect ?? '').trim();
  const redirectTo = redirect && isAllowedRedirect(redirect, env)
    ? redirect
    : undefined;

  const res = await fetch(`${base}/request-password-reset`, {
    method: 'POST',
    headers: jsonHeaders(),
    body: JSON.stringify({ email, redirectTo }),
  });

  // Deliberately not surfacing upstream failure detail: whether an address has
  // an account is not something this endpoint should confirm to a caller.
  if (!res.ok) {
    console.error(
      `password reset upstream returned ${res.status}:`,
      await res.text(),
    );
  }
  return json({ ok: true });
}

// ---- Google ----------------------------------------------------------------

/**
 * Starts Google sign-in and returns the URL for the app to open.
 *
 * `callbackURL` points at `/auth/google/finish` on this Worker, carrying the
 * app's own redirect so the finish handler knows where to send the tokens.
 * Google only ever sees a stable HTTPS URL, which is what it will accept — a
 * custom mobile scheme as a Better Auth trusted redirect is undocumented.
 */
async function googleStart(
  request: Request,
  base: string,
  env: AuthProxyEnv,
  url: URL,
): Promise<Response> {
  const body = await readJson(request);
  const redirect = String(body.redirect ?? '').trim();
  if (!redirect) return json({ error: 'redirect is required.' }, 400);
  if (!isAllowedRedirect(redirect, env)) {
    return json({ error: 'That redirect is not allowed.' }, 400);
  }

  // PKCE challenge: base64url(SHA-256(verifier)), where the verifier never
  // leaves the app. The finish route binds the code it mints to this value,
  // and /auth/exchange will only redeem that code for whoever can produce
  // the matching verifier.
  const challenge = String(body.challenge ?? '').trim().slice(0, 128);
  if (!challenge) return json({ error: 'challenge is required.' }, 400);

  const finish = new URL('/auth/google/finish', url.origin);
  finish.searchParams.set('redirect', redirect);
  finish.searchParams.set('challenge', challenge);

  const res = await fetch(`${base}/sign-in/social`, {
    method: 'POST',
    headers: jsonHeaders(),
    body: JSON.stringify({
      provider: 'google',
      callbackURL: finish.toString(),
    }),
  });

  const payload = (await res.json().catch(() => ({}))) as {
    url?: string;
    redirect?: string;
    message?: string;
  };
  if (!res.ok || !payload.url) {
    return json(
      { error: payload.message ?? `Could not start Google sign-in (${res.status}).` },
      502,
    );
  }
  return json({ url: payload.url });
}

/**
 * Where Better Auth lands after Google. Converts the cookie it just set into
 * tokens and bounces to the app.
 *
 * Tokens travel in the URL **fragment**, never the query string: a fragment is
 * not sent to servers and does not end up in access logs or `Referer`.
 */
async function googleFinish(
  request: Request,
  base: string,
  env: AuthProxyEnv,
  url: URL,
): Promise<Response> {
  const redirect = url.searchParams.get('redirect') ?? '';
  if (!redirect || !isAllowedRedirect(redirect, env)) {
    return json({ error: 'That redirect is not allowed.' }, 400);
  }

  const challenge = url.searchParams.get('challenge') ?? '';
  const secret = (env.AUTH_CODE_SECRET ?? '').trim();
  if (!challenge || !secret) {
    // Fail closed. The alternative is the old behaviour -- a reusable session
    // token in a URL fragment -- and a misconfigured Worker must not quietly
    // downgrade to it.
    return redirectWithFragment(redirect, { error: 'exchange_unavailable' });
  }

  const sessionToken = sessionTokenFromRequest(request);
  if (!sessionToken) {
    return redirectWithFragment(redirect, { error: 'no_session' });
  }

  const resolved = await resolveJwt(base, sessionToken);
  if (!resolved) {
    return redirectWithFragment(redirect, { error: 'no_token' });
  }

  // The fragment carries a code, not a credential. An intercepted code is
  // useless without the verifier, which only the app that started the flow
  // has; the previous version put a reusable session_token here, which
  // anyone who saw the URL could replay against /auth/refresh.
  return redirectWithFragment(redirect, {
    code: await mintCode(secret, sessionToken, challenge),
  });
}

function redirectWithFragment(
  redirect: string,
  params: Record<string, string>,
): Response {
  const fragment = new URLSearchParams(params).toString();
  return new Response(null, {
    status: 302,
    headers: { Location: `${redirect}#${fragment}` },
  });
}

/**
 * Redeems a one-time code for the session it stands for.
 *
 * The code is `payload.signature`, signed with [AuthProxyEnv.AUTH_CODE_SECRET]
 * and carrying the PKCE challenge. It is redeemable only by a caller holding
 * the verifier, and only for two minutes.
 *
 * Still stateless, so "one-time" is enforced by the short window and by the
 * app discarding its verifier after use, not by a server-side record. That is
 * weaker than a stored nonce and much stronger than the reusable session
 * token this replaced.
 */
async function exchange(
  request: Request,
  base: string,
  env: AuthProxyEnv,
): Promise<Response> {
  const secret = (env.AUTH_CODE_SECRET ?? '').trim();
  if (!secret) {
    return json({ error: 'AUTH_CODE_SECRET is not configured.' }, 503);
  }

  const body = await readJson(request);
  const code = String(body.code ?? '').trim();
  const verifier = String(body.verifier ?? '').trim();
  if (!code || !verifier) {
    return json({ error: 'code and verifier are required.' }, 400);
  }

  const claims = await verifyCode(secret, code);
  if (!claims) return json({ error: 'That sign-in code is not valid.' }, 400);
  if (claims.exp * 1000 < Date.now()) {
    return json({ error: 'That sign-in code has expired.' }, 400);
  }
  if ((await sha256Base64Url(verifier)) !== claims.ch) {
    return json({ error: 'That sign-in code is not for this device.' }, 400);
  }

  const resolved = await resolveJwt(base, claims.st);
  if (!resolved) return json({ error: 'Session is no longer valid.' }, 401);
  return json(withSessionToken(resolved, claims.st));
}

interface CodeClaims {
  /** Session token. */
  st: string;
  /** PKCE challenge. */
  ch: string;
  /** Unix seconds. */
  exp: number;
}

/** Two minutes: long enough for a redirect, short enough to matter. */
const CODE_TTL_SECONDS = 120;

export async function mintCode(
  secret: string,
  sessionToken: string,
  challenge: string,
): Promise<string> {
  const claims: CodeClaims = {
    st: sessionToken,
    ch: challenge,
    exp: Math.floor(Date.now() / 1000) + CODE_TTL_SECONDS,
  };
  const payload = bytesToBase64Url(
    new TextEncoder().encode(JSON.stringify(claims)),
  );
  return `${payload}.${await signHmac(secret, payload)}`;
}

export async function verifyCode(
  secret: string,
  code: string,
): Promise<CodeClaims | null> {
  const dot = code.lastIndexOf('.');
  if (dot <= 0) return null;
  const payload = code.slice(0, dot);
  const signature = code.slice(dot + 1);

  const expected = await signHmac(secret, payload);
  if (!timingSafeEqual(expected, signature)) return null;

  try {
    const claims = JSON.parse(
      new TextDecoder().decode(base64UrlToBytes(payload)),
    ) as CodeClaims;
    if (!claims.st || !claims.ch || typeof claims.exp !== 'number') {
      return null;
    }
    return claims;
  } catch {
    return null;
  }
}

async function signHmac(secret: string, data: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign(
    'HMAC',
    key,
    new TextEncoder().encode(data),
  );
  return bytesToBase64Url(new Uint8Array(sig));
}

export async function sha256Base64Url(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(value),
  );
  return bytesToBase64Url(new Uint8Array(digest));
}

/** Length-independent comparison, so a signature cannot be guessed byte by byte. */
function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlToBytes(value: string): Uint8Array {
  const b64 = value.replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

/**
 * Is this redirect one we are willing to hand tokens to?
 *
 * Compares parsed scheme, host, port and path -- NOT a string prefix. A
 * prefix match is an open redirect: `http://localhost:pw@attacker.example/`
 * starts with `http://localhost:`, and the browser reads `localhost:pw` as
 * userinfo and `attacker.example` as the host. `https://notably.app` matches
 * `https://notably.app.attacker.example` the same way. Both would have sent
 * a live session token to an attacker, because `/auth/google/finish` puts
 * the token in the fragment of whatever this function approves.
 *
 * Allowlist entries are origins, optionally with a path prefix:
 * `notably://auth`, `https://notably.app`, `http://localhost`. An entry with
 * no port accepts any port, which is what makes a moving dev-server port
 * workable without weakening the host check. An empty allowlist denies
 * everything.
 */
export function isAllowedRedirect(redirect: string, env: AuthProxyEnv): boolean {
  let target: URL;
  try {
    target = new URL(redirect);
  } catch {
    return false;
  }

  // Credentials in the authority are the whole trick. Nothing legitimate
  // needs them here, so refuse before comparing anything else.
  if (target.username !== '' || target.password !== '') return false;

  const allowed = (env.AUTH_REDIRECT_ALLOWLIST ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);

  for (const raw of allowed) {
    let allow: URL;
    try {
      allow = new URL(raw);
    } catch {
      // A malformed entry is a misconfiguration, not a reason to let
      // something through.
      continue;
    }
    if (allow.protocol !== target.protocol) continue;
    if (allow.hostname.toLowerCase() !== target.hostname.toLowerCase()) {
      continue;
    }
    if (allow.port !== '' && allow.port !== target.port) continue;

    const prefix = allow.pathname.replace(/\/+$/, '');
    if (prefix !== '') {
      const path = target.pathname.replace(/\/+$/, '');
      // Segment-wise, so /authfoo does not match an /auth prefix.
      if (path !== prefix && !path.startsWith(`${prefix}/`)) continue;
    }
    return true;
  }
  return false;
}

// ---- The one undocumented bit ----------------------------------------------

/**
 * Gets a Data API JWT for an existing session.
 *
 * **This is the function the Phase 0 spike exists to confirm.** Neon documents
 * the JWT as `session.access_token` *in the JS SDK response*, and mentions a
 * `Set-Auth-Jwt` header on `GET /get-session`, but never writes down the raw
 * HTTP contract. Rather than bet on one shape, this tries each plausible place
 * in turn and logs which one worked, so the first real run tells us the answer
 * and the rest of the system never has to care.
 *
 * Returns null when the session is simply not valid any more — the caller
 * turns that into a 401, not a 500.
 */
async function resolveJwt(
  base: string,
  sessionToken: string,
): Promise<{ access_token: string; expires_at: number; user: SessionPayload['user'] } | null> {
  const res = await fetch(`${base}/get-session`, {
    headers: {
      Accept: 'application/json',
      Cookie: cookieHeader(sessionToken),
    },
  });

  if (res.status === 401 || res.status === 403) return null;
  if (!res.ok) {
    throw new Error(`get-session failed (${res.status}): ${await res.text()}`);
  }

  // 1. The documented-ish response header.
  const headerJwt = res.headers.get('Set-Auth-Jwt');

  const body = (await res.json().catch(() => null)) as
    | {
        session?: { access_token?: string; token?: string; expiresAt?: string };
        user?: {
          id?: string;
          email?: string;
          name?: string;
          image?: string;
          createdAt?: string;
        };
        access_token?: string;
        token?: string;
      }
    | null;
  if (!body) {
    // Returning null here would mean "session invalid", which the refresh
    // route turns into 401 and the client turns into a sign-out. A 200 whose
    // body will not parse is Neon having a bad moment, not the user's session
    // ending, so it is raised and surfaces as 502 -- which the client keeps
    // the session through.
    throw new Error('get-session returned 200 with an unparseable body.');
  }

  // 2-4. The shapes the SDK is documented to expose.
  //
  // Each candidate is shape-checked before it is accepted. `session.token` is
  // the OPAQUE session identifier on some Better Auth configurations, not a
  // JWT, and handing that back as `access_token` produced a session the app
  // accepted and the Data API then rejected on every call -- a failure that
  // surfaces far from its cause. A bad shape here is better reported as an
  // upstream error than passed on.
  const jwt = [
    headerJwt,
    body.session?.access_token,
    body.access_token,
    body.session?.token,
    body.token,
  ].find(looksLikeJwt);

  if (!jwt) {
    throw new Error(
      'Neon Auth returned a session but no JWT. Checked the Set-Auth-Jwt header ' +
        'and session.access_token / access_token / session.token / token; any ' +
        'value present was not a three-segment JWT. ' +
        'Re-check the Data API token contract (docs/neon-migration.md, Phase 0 step 3).',
    );
  }
  if (!headerJwt) {
    console.log('resolveJwt: JWT came from the response body, not Set-Auth-Jwt.');
  }

  const user = body.user;
  if (!user?.id) {
    // A session with no user is not something to paper over: every downstream
    // uid — R2 prefix, entitlement, RLS row — comes from this id.
    throw new Error('Neon Auth session has no user id.');
  }

  return {
    access_token: jwt,
    expires_at: expiryOf(jwt, body.session?.expiresAt),
    user: {
      id: user.id,
      email: user.email,
      name: user.name,
      image: user.image,
      created_at: user.createdAt,
    },
  };
}

/**
 * When the app should come back for a new token.
 *
 * Read from the JWT's own `exp` where possible — that is the only value the
 * Data API actually enforces. The session's `expiresAt` is a different and
 * much longer clock, so using it would have the app sail past token expiry.
 */
/**
 * A three-segment, base64url JWT with a decodable JSON header.
 *
 * Not a verification -- the Data API verifies the signature, and this Worker
 * has no business doing it twice. This only separates a token from an opaque
 * identifier that happens to be a non-empty string.
 */
export function looksLikeJwt(value: unknown): value is string {
  if (typeof value !== 'string') return false;
  const parts = value.split('.');
  if (parts.length !== 3) return false;
  if (parts.some((p) => p.length === 0)) return false;
  try {
    const b64 = parts[0].replace(/-/g, '+').replace(/_/g, '/');
    const header = JSON.parse(
      atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4)),
    ) as { alg?: unknown };
    return typeof header.alg === 'string';
  } catch {
    return false;
  }
}

function expiryOf(jwt: string, sessionExpiresAt?: string): number {
  const parts = jwt.split('.');
  if (parts.length >= 2) {
    try {
      const b64 = parts[1].replace(/-/g, '+').replace(/_/g, '/');
      const padded = b64 + '='.repeat((4 - (b64.length % 4)) % 4);
      const claims = JSON.parse(atob(padded)) as { exp?: number };
      if (typeof claims.exp === 'number') return claims.exp;
    } catch {
      // Fall through — an unreadable payload still had a valid signature
      // upstream, so this is about scheduling, not trust.
    }
  }
  if (sessionExpiresAt) {
    const ms = Date.parse(sessionExpiresAt);
    if (!Number.isNaN(ms)) return Math.floor(ms / 1000);
  }
  // Conservative: ask again in five minutes rather than assume an hour.
  return Math.floor(Date.now() / 1000) + 300;
}

// ---- Plumbing --------------------------------------------------------------

/** Turns an upstream sign-in/sign-up response into our Session payload. */
async function sessionFrom(
  res: Response,
  base: string,
  what: string,
): Promise<Response> {
  const raw = await res.text();
  const body = (() => {
    try {
      return JSON.parse(raw) as Record<string, unknown>;
    } catch {
      return {} as Record<string, unknown>;
    }
  })();

  if (!res.ok) {
    return json({ error: friendlyError(res.status, body, what) }, res.status);
  }

  const sessionToken = sessionTokenFromSetCookie(res) ?? tokenFromBody(body);
  if (!sessionToken) {
    return json(
      {
        error:
          `Neon Auth completed ${what} but returned no session token ` +
          '(checked Set-Cookie and the response body).',
      },
      502,
    );
  }

  const resolved = await resolveJwt(base, sessionToken);
  if (!resolved) {
    return json({ error: `Neon Auth ${what} produced an unusable session.` }, 502);
  }
  return json(withSessionToken(resolved, sessionToken));
}

function withSessionToken(
  resolved: { access_token: string; expires_at: number; user: SessionPayload['user'] },
  sessionToken: string,
): SessionPayload {
  return {
    access_token: resolved.access_token,
    expires_at: resolved.expires_at,
    session_token: sessionToken,
    user: resolved.user,
  };
}

/** Some Better Auth configurations return the token in the body instead. */
function tokenFromBody(body: Record<string, unknown>): string | null {
  const direct = body['token'];
  if (typeof direct === 'string' && direct) return direct;
  const session = body['session'];
  if (session && typeof session === 'object') {
    const token = (session as { token?: unknown }).token;
    if (typeof token === 'string' && token) return token;
  }
  return null;
}

function sessionTokenFromSetCookie(res: Response): string | null {
  // `getSetCookie` is the only way to see more than one Set-Cookie; Better Auth
  // sets several, and `headers.get` would collapse them into one string.
  const all =
    typeof (res.headers as { getSetCookie?: () => string[] }).getSetCookie ===
    'function'
      ? (res.headers as unknown as { getSetCookie: () => string[] }).getSetCookie()
      : [res.headers.get('set-cookie') ?? ''];

  for (const line of all) {
    for (const name of [SESSION_COOKIE, SESSION_COOKIE_DEV]) {
      const match = line.match(new RegExp(`${escapeRegExp(name)}=([^;]+)`));
      if (match?.[1]) return decodeURIComponent(match[1]);
    }
  }
  return null;
}

function sessionTokenFromRequest(request: Request): string | null {
  const cookie = request.headers.get('Cookie') ?? '';
  for (const name of [SESSION_COOKIE, SESSION_COOKIE_DEV]) {
    const match = cookie.match(new RegExp(`${escapeRegExp(name)}=([^;]+)`));
    if (match?.[1]) return decodeURIComponent(match[1]);
  }
  return null;
}

function cookieHeader(sessionToken: string): string {
  // Send both names; the instance ignores the one it does not use, and this
  // avoids a round trip to discover which it is.
  const value = encodeURIComponent(sessionToken);
  return `${SESSION_COOKIE}=${value}; ${SESSION_COOKIE_DEV}=${value}`;
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * Upstream errors, reworded for a sign-in screen.
 *
 * Supabase needed a wall of string sniffing here because GoTrue's messages
 * varied by version. Better Auth returns a stable `code`, so this stays a
 * short switch — and nothing in it tells the user to go click around in a
 * dashboard.
 */
function friendlyError(
  status: number,
  body: Record<string, unknown>,
  what: string,
): string {
  const code = String(body['code'] ?? '').toUpperCase();
  const message = String(body['message'] ?? '');

  switch (code) {
    case 'INVALID_EMAIL_OR_PASSWORD':
    case 'INVALID_PASSWORD':
      return 'Wrong email or password.';
    case 'USER_ALREADY_EXISTS':
    case 'EMAIL_ALREADY_EXISTS':
      return 'An account already exists for that email.';
    case 'PASSWORD_TOO_SHORT':
      return 'Choose a stronger password (at least 8 characters).';
    case 'INVALID_EMAIL':
      return "That email address doesn't look right.";
    case 'EMAIL_NOT_VERIFIED':
      return 'Check your email to confirm the account, then sign in.';
  }

  if (status === 401 || status === 403) return 'Wrong email or password.';
  if (status === 429) return 'Too many attempts. Wait a moment and try again.';
  if (message) return message;
  return `Could not complete ${what} (${status}).`;
}

async function readJson(request: Request): Promise<Record<string, unknown>> {
  try {
    const body = await request.json();
    return body && typeof body === 'object'
      ? (body as Record<string, unknown>)
      : {};
  } catch {
    return {};
  }
}

function jsonHeaders(): Record<string, string> {
  return { 'Content-Type': 'application/json', Accept: 'application/json' };
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}
