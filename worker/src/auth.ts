/** Extracts and verifies a Neon Auth access token, returning the user's uid. */

export interface AuthEnv {
  /**
   * Managed Better Auth base URL, e.g.
   * https://ep-example.neonauth.us-east-1.aws.neon.tech/neondb/auth
   *
   * Read the real value for a branch from
   * GET /projects/{project_id}/branches/{branch_id}/auth on the Neon API.
   */
  NEON_AUTH_BASE_URL: string;
}

export interface AuthUser {
  uid: string;
  email?: string;
  name?: string;
}

export async function requireUid(
  request: Request,
  env: AuthEnv,
): Promise<string> {
  const user = await requireUser(request, env);
  return user.uid;
}

/** Verified Neon Auth user with optional profile fields from the token. */
export async function requireUser(
  request: Request,
  env: AuthEnv,
): Promise<AuthUser> {
  const header = request.headers.get('Authorization') ?? '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : '';
  if (!token) throw new Error('Missing Authorization header.');
  return verifyNeonToken(token, env);
}

type JwtHeader = { alg: string; typ?: string; kid?: string };
type JwtPayload = {
  iss?: string;
  sub?: string;
  exp?: number;
  iat?: number;
  email?: string;
  name?: string;
  role?: string;
};

/** Clock skew allowance, so a token minted a second ago is not "not yet valid". */
const CLOCK_SKEW_SECONDS = 60;

/**
 * Verifies a Neon Auth (Managed Better Auth) access token against the
 * instance's JWKS.
 *
 * Deliberately **not** checking `iss` or `aud`: Neon documents the issued
 * claims as `sub`, `email`, `role`, `exp` and `iat`, and says nothing about
 * either of those two. Requiring an undocumented claim is how you ship a
 * Worker that rejects every token the day Neon adds or renames one. What
 * actually binds a token to our project is the JWKS URL, which comes from our
 * own config and nowhere else — so a token signed by a different Neon Auth
 * instance fails the signature check regardless of what it claims.
 *
 * `role` IS checked. Neon issues `role: "authenticated"` for a signed-in user
 * and omits the claim for anonymous tokens from `/token/anonymous`. An
 * anonymous token must never resolve to a uid here, because a uid is what
 * scopes an R2 prefix and a billing entitlement.
 */
export async function verifyNeonToken(
  token: string,
  env: AuthEnv,
): Promise<AuthUser> {
  const baseUrl = normalizeAuthBaseUrl(env.NEON_AUTH_BASE_URL);
  if (!baseUrl) throw new Error('NEON_AUTH_BASE_URL is not configured.');

  const [rawHeader, rawPayload, rawSignature] = token.split('.');
  if (!rawHeader || !rawPayload || !rawSignature) {
    throw new Error('Malformed token.');
  }

  const header = JSON.parse(decodeBase64Url(rawHeader)) as JwtHeader;
  const payload = JSON.parse(decodeBase64Url(rawPayload)) as JwtPayload;

  assertClaims(payload);

  const data = new TextEncoder().encode(`${rawHeader}.${rawPayload}`);
  const signature = base64UrlToBytes(rawSignature);

  const valid = await verifyAgainstJwks(baseUrl, header, data, signature);
  if (!valid) throw new Error('Invalid token signature.');

  return {
    uid: payload.sub!,
    email: payload.email,
    name: payload.name,
  };
}

/** Auth base URL without a trailing slash. */
export function normalizeAuthBaseUrl(raw: string | undefined): string {
  return (raw ?? '').trim().replace(/\/+$/, '');
}

function assertClaims(payload: JwtPayload): void {
  if (!payload.sub) throw new Error('Token has no subject.');

  const now = Math.floor(Date.now() / 1000);
  if (!payload.exp || payload.exp + CLOCK_SKEW_SECONDS < now) {
    throw new Error('Token expired.');
  }
  if (payload.iat && payload.iat - CLOCK_SKEW_SECONDS > now) {
    throw new Error('Token is not valid yet.');
  }
  if (payload.role !== 'authenticated') {
    throw new Error('Token is not for a signed-in user.');
  }
}

// ---- JWKS ------------------------------------------------------------------

type Jwk = JsonWebKey & { kid?: string; alg?: string };

interface JwksCacheEntry {
  keys: Jwk[];
  fetchedAt: number;
}

/**
 * Cached per Worker isolate. Fetching JWKS on every request would put a second
 * network round trip in front of every file read.
 */
const jwksCache = new Map<string, JwksCacheEntry>();
const JWKS_TTL_MS = 10 * 60 * 1000;

/**
 * How long cached keys keep being trusted while refreshes fail.
 *
 * Without a bound, a JWKS outage meant the last keys fetched were trusted
 * until the isolate recycled -- including a key Neon had retired after a
 * compromise. An hour rides out an ordinary outage; past it, verification
 * fails closed until a refresh succeeds.
 */
export const JWKS_MAX_STALE_MS = 60 * 60 * 1000;

async function fetchJwks(baseUrl: string, force: boolean): Promise<Jwk[]> {
  const cached = jwksCache.get(baseUrl);
  if (
    !force &&
    cached &&
    Date.now() - cached.fetchedAt < JWKS_TTL_MS &&
    cached.keys.length > 0
  ) {
    return cached.keys;
  }

  // A stale key beats a 401 to the app: signatures stay verifiable across a
  // brief JWKS outage, and a rotated-out key just fails the check below.
  // Both failure shapes get the same treatment -- an upstream 5xx and a
  // connection that never answered are the same event as far as this Worker
  // is concerned, and only catching the first turned a dropped connection
  // into "not signed in" for a token that was perfectly valid.
  // One rule for both failure shapes, so neither can outlive the bound.
  const usableStale = (): Jwk[] | null =>
    cached &&
    cached.keys.length > 0 &&
    Date.now() - cached.fetchedAt < JWKS_MAX_STALE_MS
      ? cached.keys
      : null;

  let res: Response;
  try {
    res = await fetch(`${baseUrl}/.well-known/jwks.json`, {
      headers: { Accept: 'application/json' },
    });
  } catch (e) {
    const stale = usableStale();
    if (stale) return stale;
    throw new Error(`Failed to reach JWKS: ${(e as Error).message}`);
  }
  if (!res.ok) {
    const stale = usableStale();
    if (stale) return stale;
    throw new Error(`Failed to fetch JWKS (${res.status}).`);
  }
  const body = (await res.json()) as { keys?: Jwk[] };
  const keys = body.keys ?? [];
  if (keys.length === 0) throw new Error('JWKS has no keys.');
  jwksCache.set(baseUrl, { keys, fetchedAt: Date.now() });
  return keys;
}

async function verifyAgainstJwks(
  baseUrl: string,
  header: JwtHeader,
  data: Uint8Array,
  signature: Uint8Array,
): Promise<boolean> {
  let keys = await fetchJwks(baseUrl, false);
  let jwk = selectKey(keys, header);

  // Unknown `kid` means the instance almost certainly rotated its keys since
  // this isolate last looked. Refetch once before calling the token invalid.
  if (!jwk && header.kid) {
    keys = await fetchJwks(baseUrl, true);
    jwk = selectKey(keys, header);
  }
  if (!jwk) throw new Error('No JWKS key matches this token.');

  const key = await importVerifyKey(jwk, header.alg);
  if (header.alg === 'EdDSA') {
    return crypto.subtle.verify('Ed25519', key, signature, data);
  }
  if (header.alg === 'ES256') {
    return crypto.subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' },
      key,
      signature,
      data,
    );
  }
  return crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, signature, data);
}

function selectKey(keys: Jwk[], header: JwtHeader): Jwk | undefined {
  if (header.kid) {
    const byKid = keys.find((k) => k.kid === header.kid);
    if (byKid) return byKid;
    // With a kid present and unmatched, do not silently fall back to another
    // key — that is how a rotated-out key quietly keeps validating.
    return undefined;
  }
  return keys.find((k) => !k.alg || k.alg === header.alg) ?? keys[0];
}

function importVerifyKey(jwk: Jwk, alg: string): Promise<CryptoKey> {
  switch (alg) {
    case 'EdDSA':
      // Neon documents EdDSA for Managed Better Auth. Workers expose it as
      // Ed25519; the JWK is OKP/Ed25519 rather than EC, so it cannot share
      // the ES256 branch.
      return crypto.subtle.importKey(
        'jwk',
        jwk,
        { name: 'Ed25519' },
        false,
        ['verify'],
      );
    case 'ES256':
      return crypto.subtle.importKey(
        'jwk',
        jwk,
        { name: 'ECDSA', namedCurve: 'P-256' },
        false,
        ['verify'],
      );
    case 'RS256':
      return crypto.subtle.importKey(
        'jwk',
        jwk,
        { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
        false,
        ['verify'],
      );
    default:
      throw new Error(`Unexpected token algorithm: ${alg}`);
  }
}

// ---- base64url -------------------------------------------------------------

function decodeBase64Url(value: string): string {
  return new TextDecoder().decode(base64UrlToBytes(value));
}

function base64UrlToBytes(value: string): Uint8Array {
  const base64 = value.replace(/-/g, '+').replace(/_/g, '/');
  const padded = base64.padEnd(
    base64.length + ((4 - base64.length % 4) % 4),
    '=',
  );
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}
