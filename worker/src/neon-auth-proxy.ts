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
 *   POST /auth/password-reset {email}                   -> {ok:true}
 *   GET  /auth/reset?token=…                            -> HTML form
 *   POST /auth/reset          (form) token, password    -> HTML result
 *   POST /auth/google/start   {redirect, challenge}     -> {url}
 *   POST /auth/exchange       {code, verifier}         -> Session
 *   GET  /auth/google/go?flow=…                         -> sets flow cookie, 302 to Google
 *   GET  /auth/google/finish?flow=…                     -> 302, one-time code in #fragment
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
   * R2, which holds pending OAuth codes.
   *
   * The code in a callback URL is an opaque random id and nothing else; the
   * session it stands for lives here, server-side, and is deleted when the
   * code is redeemed.
   */
  BUCKET: R2Bucket;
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
      return passwordReset(request, base, url);
    case 'GET /auth/reset':
      return resetPage(url);
    case 'POST /auth/reset':
      return resetSubmit(request, base);
    case 'POST /auth/exchange':
      return exchange(request, base, env);
    case 'POST /auth/google/start':
      return googleStart(request, base, env, url);
    case 'GET /auth/google/go':
      return googleGo(env, url);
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
  url: URL,
): Promise<Response> {
  const body = await readJson(request);
  const email = String(body.email ?? '').trim().toLowerCase();
  if (!email) return json({ error: 'email is required.' }, 400);

  // Always this Worker's own reset page, whatever the client asks for. The
  // app used to pass its OAuth redirect here, and nothing at that address
  // could take a new password: users got the email and could not finish.
  // A page served from here works on whichever device opens the email --
  // which is often not the one that asked -- and leaves no client-chosen
  // destination for a reset token to be sent to.
  const redirectTo = new URL('/auth/reset', url.origin).toString();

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

// ---- Password reset page ---------------------------------------------------

/** Better Auth's default minimum; checked here too so the page can say so. */
const MIN_PASSWORD_LENGTH = 8;

/**
 * Where the reset email lands. Better Auth verifies the emailed link, then
 * redirects here with `?token=` -- or `?error=INVALID_TOKEN` for a stale one.
 */
export function resetPage(url: URL): Response {
  const token = url.searchParams.get('token') ?? '';
  if (url.searchParams.get('error') || !token) {
    return resetHtml(
      'This reset link has expired',
      '<p>Reset links work once and only for a short while. Request a new '
        + 'one from the sign-in screen in Notably.</p>',
      400,
    );
  }
  return resetHtml('Choose a new password', resetForm(token));
}

export async function resetSubmit(
  request: Request,
  base: string,
): Promise<Response> {
  let form: FormData;
  try {
    form = await request.formData();
  } catch {
    return resetHtml('Something went wrong', '<p>Open the link from your email again.</p>', 400);
  }
  const token = String(form.get('token') ?? '');
  const password = String(form.get('password') ?? '');
  const confirm = String(form.get('confirm') ?? '');

  if (!token) {
    return resetHtml('This reset link has expired', '<p>Request a new one from Notably.</p>', 400);
  }
  if (password.length < MIN_PASSWORD_LENGTH) {
    return resetHtml(
      'Choose a new password',
      `<p class="error">Use at least ${MIN_PASSWORD_LENGTH} characters.</p>${resetForm(token)}`,
      400,
    );
  }
  if (password !== confirm) {
    return resetHtml(
      'Choose a new password',
      `<p class="error">The two passwords did not match.</p>${resetForm(token)}`,
      400,
    );
  }

  const retry = () =>
    resetHtml(
      'Choose a new password',
      '<p class="error">Notably could not be reached, so your password was not '
        + 'changed. Your link still works &mdash; try again.</p>'
        + resetForm(token),
      503,
    );

  let res: Response;
  try {
    res = await fetch(`${base}/reset-password`, {
      method: 'POST',
      headers: jsonHeaders(),
      body: JSON.stringify({ newPassword: password, token }),
    });
  } catch (e) {
    console.error('reset-password upstream unreachable:', e);
    return retry();
  }
  if (!res.ok) {
    const text = await res.text();
    console.error(`reset-password upstream returned ${res.status}:`, text);
    // Only a rejection of the token itself means the link is spent. A 5xx or
    // a rate limit is temporary, and telling the user their link expired sent
    // them back to request another for no reason.
    let code = '';
    try {
      code = String((JSON.parse(text) as { code?: unknown }).code ?? '');
    } catch {
      // Not JSON: decided by status alone.
    }
    const tokenRejected = code === 'INVALID_TOKEN'
      || (res.status >= 400 && res.status < 500 && res.status !== 429);
    if (!tokenRejected) return retry();
    return resetHtml(
      'This reset link has expired',
      '<p>Your password was not changed. Request a new link from the sign-in '
        + 'screen in Notably.</p>',
      400,
    );
  }
  return resetHtml(
    'Password changed',
    '<p>You can now sign in to Notably with your new password.</p>',
  );
}

function resetForm(token: string): string {
  return `<form method="post" action="/auth/reset">
  <input type="hidden" name="token" value="${escapeHtml(token)}">
  <label>New password<input type="password" name="password" autocomplete="new-password" minlength="${MIN_PASSWORD_LENGTH}" required autofocus></label>
  <label>Confirm<input type="password" name="confirm" autocomplete="new-password" minlength="${MIN_PASSWORD_LENGTH}" required></label>
  <button type="submit">Change password</button>
</form>`;
}

function resetHtml(title: string, body: string, status = 200): Response {
  const html = `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>${escapeHtml(title)} - Notably</title>
<style>
body{font:16px/1.5 system-ui,sans-serif;max-width:26rem;margin:12vh auto;padding:0 1.25rem;color:#1d1d1f;background:#f6f6f4}
h1{font-size:1.35rem;margin:0 0 1rem}label{display:block;margin:.9rem 0 0;font-size:.9rem;color:#555}
input[type=password]{display:block;width:100%;box-sizing:border-box;margin-top:.3rem;padding:.65rem .75rem;font:inherit;border:1px solid #ccc;border-radius:12px;background:#fff}
button{margin-top:1.25rem;width:100%;padding:.75rem;font:inherit;font-weight:600;border:0;border-radius:12px;background:#4f46e5;color:#fff}
.error{color:#b42318}
</style></head>
<body><h1>${escapeHtml(title)}</h1>${body}</body></html>`;
  return new Response(html, {
    status,
    headers: {
      'Content-Type': 'text/html; charset=utf-8',
      // The token is in this page's URL: never cache it, never leak it in a
      // Referer, never let another site frame the form.
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
      'X-Frame-Options': 'DENY',
      'Content-Security-Policy':
        "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
    },
  });
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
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

  // The finish URL names a flow, not a challenge: the challenge and redirect
  // are recorded here and read back at finish, so nothing on the callback URL
  // can change what the minted code is bound to or where it is sent.
  const flowId = randomId();
  const finish = new URL('/auth/google/finish', url.origin);
  finish.searchParams.set('flow', flowId);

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

  await putFlow(env.BUCKET, flowId, {
    ch: challenge,
    redirect,
    provider: payload.url,
    exp: Math.floor(Date.now() / 1000) + FLOW_TTL_SECONDS,
  });

  // The app opens this, not Google directly: /go sets the cookie that ties
  // the flow to the browser that runs it, then forwards to Google.
  const go = new URL('/auth/google/go', url.origin);
  go.searchParams.set('flow', flowId);
  return json({ url: go.toString() });
}

/**
 * Binds a flow to the browser that will run it, then forwards to Google.
 *
 * Without this, /finish minted a code for whatever challenge and session it
 * was handed: anyone could start a flow, then send a signed-in victim to its
 * finish URL and get a code for the victim's session bound to *their* own
 * verifier. The cookie set here exists only in the browser that opened this
 * flow, so that finish URL fails in anyone else's.
 */
async function googleGo(env: AuthProxyEnv, url: URL): Promise<Response> {
  const flowId = url.searchParams.get('flow') ?? '';
  const flow = await readFlow(env.BUCKET, flowId);
  if (!flow || flow.exp * 1000 < Date.now()) {
    return json({ error: 'That sign-in has expired. Start again from the app.' }, 400);
  }
  return new Response(null, {
    status: 302,
    headers: {
      // Only ever a URL this Worker got back from Better Auth for this flow.
      Location: flow.provider,
      'Set-Cookie': flowCookie(flowId, FLOW_TTL_SECONDS),
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
    },
  });
}

interface FlowRecord {
  /** PKCE challenge the minted code will be bound to. */
  ch: string;
  /** Already checked against the allowlist when the flow started. */
  redirect: string;
  /** The provider URL /go forwards to. */
  provider: string;
  /** Unix seconds. */
  exp: number;
}

/** Ten minutes: a Google consent screen, a password, maybe a 2FA prompt. */
const FLOW_TTL_SECONDS = 600;
const FLOW_PREFIX = 'auth/flows/';
const CLAIM_PREFIX = 'auth/claims/';
const FLOW_COOKIE = '__Host-notably_flow';

async function flowKey(flowId: string): Promise<string> {
  return FLOW_PREFIX + (await sha256Base64Url(`flow:${flowId}`));
}

async function putFlow(
  bucket: R2Bucket,
  flowId: string,
  flow: FlowRecord,
): Promise<void> {
  await bucket.put(await flowKey(flowId), JSON.stringify(flow));
}

async function readFlow(
  bucket: R2Bucket,
  flowId: string,
): Promise<FlowRecord | null> {
  if (!/^[A-Za-z0-9_-]{16,64}$/.test(flowId)) return null;
  const object = await bucket.get(await flowKey(flowId));
  if (!object) return null;
  try {
    const flow = JSON.parse(await object.text()) as FlowRecord;
    if (!flow.ch || !flow.redirect || !flow.provider || typeof flow.exp !== 'number') {
      return null;
    }
    return flow;
  } catch {
    return null;
  }
}

/**
 * Atomically marks [name] as used. True for exactly one caller.
 *
 * R2 evaluates `If-None-Match: *` as part of the write that commits, so two
 * concurrent claims cannot both succeed. This is what makes codes and flows
 * single-use; reading and then deleting could not, because two requests can
 * both read before either deletes.
 */
export async function claimOnce(bucket: R2Bucket, name: string): Promise<boolean> {
  const written = await bucket.put(CLAIM_PREFIX + name, '', {
    onlyIf: new Headers({ 'If-None-Match': '*' }),
  });
  return written !== null;
}

function flowCookie(flowId: string, maxAge: number): string {
  return `${FLOW_COOKIE}=${flowId}; Max-Age=${maxAge}; Path=/; Secure; HttpOnly; SameSite=Lax`;
}

function flowIdFromCookie(request: Request): string | null {
  const cookie = request.headers.get('Cookie') ?? '';
  const match = cookie.match(new RegExp(`${escapeRegExp(FLOW_COOKIE)}=([A-Za-z0-9_-]+)`));
  return match?.[1] ?? null;
}

function sameString(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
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
  const flowId = url.searchParams.get('flow') ?? '';
  const flow = await readFlow(env.BUCKET, flowId);
  // Re-checked: the allowlist can have changed since the flow started.
  if (!flow || !isAllowedRedirect(flow.redirect, env)) {
    return json({ error: 'That sign-in is not valid. Start again from the app.' }, 400);
  }
  const redirect = flow.redirect;
  if (flow.exp * 1000 < Date.now()) {
    return redirectWithFragment(redirect, { error: 'expired' });
  }

  // The browser finishing the flow must be the one /go started it in.
  const cookieFlow = flowIdFromCookie(request);
  if (!cookieFlow || !sameString(cookieFlow, flowId)) {
    return redirectWithFragment(redirect, { error: 'wrong_browser' });
  }

  // One code per flow, however many times this URL is loaded.
  if (!(await claimOnce(env.BUCKET, `flow-${await sha256Base64Url(flowId)}`))) {
    return redirectWithFragment(redirect, { error: 'expired' });
  }
  await env.BUCKET.delete(await flowKey(flowId));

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
    code: await issueCode(env.BUCKET, sessionToken, flow.ch),
  });
}

function redirectWithFragment(
  redirect: string,
  params: Record<string, string>,
): Response {
  const fragment = new URLSearchParams(params).toString();
  return new Response(null, {
    status: 302,
    headers: {
      Location: `${redirect}#${fragment}`,
      // The flow is over either way; do not leave its cookie behind.
      'Set-Cookie': flowCookie('', 0),
      'Cache-Control': 'no-store',
    },
  });
}

/**
 * Redeems a one-time code for the session it stands for.
 *
 * The code is an opaque random id. Everything it stands for -- the session
 * token and the PKCE challenge -- lives in R2 under that id and is deleted
 * on redemption, so a code that has been used is worthless and a code that
 * has been *seen* reveals nothing.
 *
 * The first attempt at this signed a JSON payload with HMAC and put it in
 * the URL. That was wrong: HMAC proves integrity, not confidentiality, and
 * anyone who saw the callback could base64-decode the session token straight
 * out of the code. Signing a credential is not the same as not sending one.
 */
async function exchange(
  request: Request,
  base: string,
  env: AuthProxyEnv,
): Promise<Response> {
  const body = await readJson(request);
  const code = String(body.code ?? '').trim();
  const verifier = String(body.verifier ?? '').trim();
  if (!code || !verifier) {
    return json({ error: 'code and verifier are required.' }, 400);
  }

  const redeemed = await redeemCode(env.BUCKET, code, verifier);
  if (!redeemed.ok) {
    const message = {
      invalid: 'That sign-in code is not valid.',
      expired: 'That sign-in code has expired.',
      wrong_device: 'That sign-in code is not for this device.',
      used: 'That sign-in code has already been used.',
    }[redeemed.reason];
    return json({ error: message }, 400);
  }
  const claims = redeemed.claims;

  const resolved = await resolveJwt(base, claims.st);
  if (!resolved) return json({ error: 'Session is no longer valid.' }, 401);
  return json(withSessionToken(resolved, claims.st));
}

interface CodeClaims {
  /** Session token. Never leaves the Worker and R2. */
  st: string;
  /** PKCE challenge: base64url(SHA-256(verifier)). */
  ch: string;
  /** Unix seconds. */
  exp: number;
}

/** Two minutes: long enough for a redirect, short enough to matter. */
const CODE_TTL_SECONDS = 120;

const CODE_PREFIX = 'auth/codes/';

/**
 * Stores a pending code and returns the opaque id that stands for it.
 *
 * The id is the only secret, and the bucket never sees it. The object is
 * *named* by one HKDF output of the id and *encrypted* (AES-GCM) under
 * another, so someone with read access to the whole bucket finds a hashed
 * name and ciphertext -- not a session token they could replay. Only the
 * holder of the id, which travels in a URL fragment to the device that asked
 * for it, can find the record or read it.
 *
 * Abandoned codes (a flow started and never finished) are not deleted here;
 * an R2 lifecycle rule on `auth/` expires them. See wrangler.toml. Being
 * ciphertext, a leftover record is still worthless without its id.
 */
export async function issueCode(
  bucket: R2Bucket,
  sessionToken: string,
  challenge: string,
): Promise<string> {
  const id = randomId();
  const claims: CodeClaims = {
    st: sessionToken,
    ch: challenge,
    exp: Math.floor(Date.now() / 1000) + CODE_TTL_SECONDS,
  };
  const { objectKey, cipherKey } = await codeKeys(id);
  const iv = new Uint8Array(12);
  crypto.getRandomValues(iv);
  const sealed = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv },
      cipherKey,
      new TextEncoder().encode(JSON.stringify(claims)),
    ),
  );
  const blob = new Uint8Array(iv.length + sealed.length);
  blob.set(iv);
  blob.set(sealed, iv.length);
  await bucket.put(objectKey, bytesToBase64Url(blob));
  return id;
}

export type Redemption =
  | { ok: true; claims: CodeClaims }
  | { ok: false; reason: 'invalid' | 'expired' | 'wrong_device' | 'used' };

/**
 * Redeems a code for the caller holding its verifier -- once.
 *
 * The verifier is checked *before* anything is consumed. Deleting first let
 * anyone who glimpsed a code burn it without the verifier, and the real app
 * then got "invalid code" and had to start over. A failed proof now leaves
 * the record exactly as it was.
 *
 * The redemption itself is an atomic create-once claim, not read-then-delete:
 * two requests with the right verifier could both read the record before
 * either deleted it, and both left with credentials.
 */
export async function redeemCode(
  bucket: R2Bucket,
  id: string,
  verifier: string,
): Promise<Redemption> {
  // The id arrives from a URL. It no longer forms the key directly, but a
  // shape check is still the cheapest way to turn garbage away.
  if (!/^[A-Za-z0-9_-]{16,64}$/.test(id)) return { ok: false, reason: 'invalid' };

  const { objectKey, cipherKey } = await codeKeys(id);
  const object = await bucket.get(objectKey);
  if (!object) return { ok: false, reason: 'invalid' };

  let claims: CodeClaims;
  try {
    const blob = base64UrlToBytes(await object.text());
    const plain = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: blob.slice(0, 12) },
      cipherKey,
      blob.slice(12),
    );
    claims = JSON.parse(new TextDecoder().decode(plain)) as CodeClaims;
    if (!claims.st || !claims.ch || typeof claims.exp !== 'number') {
      return { ok: false, reason: 'invalid' };
    }
  } catch {
    return { ok: false, reason: 'invalid' };
  }

  if (claims.exp * 1000 < Date.now()) return { ok: false, reason: 'expired' };
  if (!sameString(await sha256Base64Url(verifier), claims.ch)) {
    return { ok: false, reason: 'wrong_device' };
  }

  // Named by the same hash as the record, so the claim reveals nothing either.
  if (!(await claimOnce(bucket, `code-${objectKey.slice(CODE_PREFIX.length)}`))) {
    return { ok: false, reason: 'used' };
  }
  await bucket.delete(objectKey);
  return { ok: true, claims };
}

/** Object name and cipher key for a code, both derived from the id alone. */
async function codeKeys(
  id: string,
): Promise<{ objectKey: string; cipherKey: CryptoKey }> {
  const encoder = new TextEncoder();
  const material = await crypto.subtle.importKey(
    'raw',
    encoder.encode(id),
    { name: 'HKDF' },
    false,
    ['deriveBits', 'deriveKey'],
  );
  const salt = new Uint8Array(0);
  const name = await crypto.subtle.deriveBits(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt,
      info: encoder.encode('notably/auth-code/name'),
    },
    material,
    256,
  );
  const cipherKey = await crypto.subtle.deriveKey(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt,
      info: encoder.encode('notably/auth-code/key'),
    },
    material,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt'],
  );
  return {
    objectKey: CODE_PREFIX + bytesToBase64Url(new Uint8Array(name)),
    cipherKey,
  };
}

function base64UrlToBytes(value: string): Uint8Array {
  const b64 = value.replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function randomId(): string {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return bytesToBase64Url(bytes);
}

export async function sha256Base64Url(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(value),
  );
  return bytesToBase64Url(new Uint8Array(digest));
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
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
export function isAllowedRedirect(
  redirect: string,
  // Only the list, so this stays callable (and testable) without a bucket.
  env: Pick<AuthProxyEnv, 'AUTH_REDIRECT_ALLOWLIST'>,
): boolean {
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
    // `new URL('https://x:443').port` is '' -- the parser drops a default
    // port -- so an entry that *names* 443 looked like a wildcard. Read
    // whether the entry spelled a port from the raw text, and when it did,
    // compare effective ports. An entry with no port stays a wildcard, which
    // the localhost dev flow relies on.
    if (entryNamesPort(raw)) {
      if (effectivePort(allow) !== effectivePort(target)) continue;
    }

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

function entryNamesPort(raw: string): boolean {
  return /^[a-z][a-z0-9+.-]*:\/\/(\[[^\]]*\]|[^/?#@:]*):\d+(?:[/?#]|$)/i.test(raw);
}

function effectivePort(u: URL): string {
  if (u.port !== '') return u.port;
  if (u.protocol === 'https:') return '443';
  if (u.protocol === 'http:') return '80';
  return '';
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
export async function resolveJwt(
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

  // Read as text and parse here, because `null` and "unparseable" have to be
  // told apart and `.json().catch(() => null)` collapses them. Better Auth
  // answers 200 with a literal `null` when there is no session, which must
  // stay a 401 (the client signs out); a body that will not parse is Neon
  // having a bad moment, which must be a 502 (the client keeps the session).
  const text = await res.text();
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new Error('get-session returned 200 with an unparseable body.');
  }
  if (parsed === null) return null;

  const body = parsed as {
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
  } | null;
  // Only a literal `null` (handled above) means "no session". `false`, `0`,
  // a string, an array: none of those is a shape Better Auth sends, so they
  // are an upstream fault and must not become a 401 that signs the user out.
  if (typeof body !== 'object' || body === null || Array.isArray(body)) {
    throw new Error('get-session returned 200 with a non-object body.');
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
    const decode = (part: string): unknown => {
      const b64 = part.replace(/-/g, '+').replace(/_/g, '/');
      return JSON.parse(atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4)));
    };
    const header = decode(parts[0]) as { alg?: unknown } | null;
    if (!header || typeof header.alg !== 'string') return false;
    // The payload too. A readable header over a corrupt payload passed, won
    // over a valid body token because the header source is tried first, and
    // produced a session the Data API rejected on every call.
    const claims = decode(parts[1]);
    return typeof claims === 'object' && claims !== null && !Array.isArray(claims);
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
