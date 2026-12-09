/**
 * Notably file service.
 *
 * Notes sync via Neon Postgres (Data API); source files (PDFs, images) live in
 * Cloudflare R2 — 10 GB free with no egress charges, which matters when a
 * single textbook is 150 MB.
 *
 * R2 credentials must never ship inside the app, so this Worker sits in
 * front: it verifies the caller's Neon Auth access token, then reads or writes
 * objects strictly under that user's own `users/{uid}/` prefix.
 *
 * Billing (PayMongo card / GCash / Maya) uses the same auth and stores entitlement
 * JSON beside each user's files in R2.
 */

import { requireUid } from './auth';
import { finishSettledPurges, isUserDeleted } from './admin-data';
import { purgeUserData } from './neon-sql';
import { MAX_UPLOAD_MS, deadlineStream } from './upload-deadline';
import { handleAiGenerate, handleAiUsage } from './ai/gateway';
import { handleIdentificationArt } from './ai/identification-art';
import { handleAdmin } from './admin';
import { handleAuthProxy } from './neon-auth-proxy';
import { handleUserTelemetry } from './user-telemetry';
import { deleteDeviceToken, saveDeviceToken } from './notifications';
import {
  handleBillingCheckout,
  handleBillingEntitlement,
  handleBillingPayments,
  handleBillingReturn,
  handleBillingStatus,
  handleBillingWebhook,
  handleBillingVoucherValidate,
  payMongoConfigured,
} from './billing';

export interface Env {
  /** R2 bucket binding (see wrangler.toml). */
  BUCKET: R2Bucket;
  /** Managed Better Auth base URL — verifies every caller token. */
  NEON_AUTH_BASE_URL: string;
  /** Data API root — `public.admins` reads with the caller's JWT. */
  NEON_DATA_API_URL?: string;
  /** Owner connection string. Secret — reads every account's rows. */
  NEON_DATABASE_URL?: string;
  /** Control-plane ids + key — create and delete identities. Secret. */
  NEON_PROJECT_ID?: string;
  NEON_BRANCH_ID?: string;
  NEON_API_KEY?: string;
  /** Firebase service-account JSON, for FCM push. Optional. */
  FIREBASE_SERVICE_ACCOUNT?: string;
  /** PayMongo secret API key — set via `wrangler secret put PAYMONGO_SECRET_KEY`. */
  PAYMONGO_SECRET_KEY?: string;
  /** PayMongo webhook signing secret — `wrangler secret put PAYMONGO_WEBHOOK_SECRET`. */
  PAYMONGO_WEBHOOK_SECRET?: string;
  /** Allowed OAuth redirect prefixes, comma-separated. Empty denies all. */
  AUTH_REDIRECT_ALLOWLIST?: string;
  /** Bootstrap super-admin Neon Auth user ids (comma-separated). */
  ADMIN_UIDS?: string;

  // ---- AI gateway ---------------------------------------------------
  /** Usage and budget counters. Without it, spending is untracked. */
  AI_USAGE?: D1Database;
  /** Workers AI binding — the free-tier first choice. */
  AI?: { run: (model: string, input: unknown) => Promise<unknown> };
  /** Never sent to the client; the app calls /ai/generate instead. */
  GEMINI_API_KEY?: string;
  OPENROUTER_API_KEY?: string;
  AI_TEXT_PROVIDER?: string;
  AI_TEXT_MODEL?: string;
  AI_VISION_PROVIDER?: string;
  AI_VISION_MODEL?: string;
  AI_FALLBACK_PROVIDER?: string;
  AI_FALLBACK_MODEL?: string;
  AI_PREMIUM_PROVIDER?: string;
  AI_PREMIUM_MODEL?: string;
  AI_QUALITY?: string;
  AI_PROMPT_VERSION?: string;
  AI_CACHE_ENABLED?: string;
  AI_CACHE_SCOPE?: string;
  ENABLE_IMAGE_GENERATION?: string;
  MONTHLY_AI_BUDGET?: string;
  WARNING_BUDGET?: string;
  MAX_AI_REQUESTS_PER_USER?: string;
  MAX_VISION_REQUESTS_PER_USER?: string;
  MAX_QUESTIONS_PER_GENERATION?: string;
  MAX_DOCUMENT_PROCESSING_MB?: string;
}

const CORS_HEADERS: Record<string, string> = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,HEAD,PUT,POST,PATCH,DELETE,OPTIONS',
  'Access-Control-Allow-Headers': 'Authorization,Content-Type',
  'Access-Control-Max-Age': '86400',
};

export default {
  /**
   * Cron (see `[triggers]` in wrangler.toml): finishes account deletions
   * whose settle window has passed. See `settlePendingPurge`.
   */
  async scheduled(
    _controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext,
  ): Promise<void> {
    ctx.waitUntil(
      // Rows are purged again too: an access token issued before the
      // deletion stays valid until it expires (well inside the settle
      // window), and RLS checks only that the row's owner is the token's
      // subject -- not that the account still exists.
      finishSettledPurges(env.BUCKET, Date.now(), {
        purgeRows: (uid) => purgeUserData(env.NEON_DATABASE_URL, uid),
      }).then((n) => {
        if (n > 0) console.log(`Finished ${n} settled account deletion(s).`);
      }),
    );
  },

  async fetch(request: Request, env: Env): Promise<Response> {
    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    const url = new URL(request.url);

    // ---- Auth (Neon Auth proxy: cookie session -> bearer JWT) -------
    if (url.pathname.startsWith('/auth/')) {
      return handleAuthRoutes(request, env, url);
    }

    // ---- Admin (voucher management) ---------------------------------
    if (url.pathname.startsWith('/admin/')) {
      return handleAdminRoutes(request, env, url);
    }

    // ---- User telemetry (heartbeat, bugs, AI usage) -----------------
    if (url.pathname.startsWith('/user/')) {
      return handleUserRoutes(request, env, url);
    }

    // ---- Billing (PayMongo) -----------------------------------------
    if (url.pathname.startsWith('/billing/')) {
      return handleBilling(request, env, url);
    }

    // ---- AI gateway --------------------------------------------------
    // The only route allowed to hold a model vendor's key.
    if (url.pathname.startsWith('/ai/')) {
      return handleAiRoutes(request, env, url);
    }

    const key = url.searchParams.get('key');

    let uid: string;
    try {
      uid = await requireUid(request, env);
    } catch (e) {
      return json({ error: (e as Error).message }, 401);
    }

    if (!key) return json({ error: 'Missing "key" parameter.' }, 400);

    // Hard scoping: a token for one user can only ever touch that user's
    // prefix, whatever key string they send.
    const objectKey = `users/${uid}/${stripLeadingSlashes(key)}`;
    const route = `${request.method} ${url.pathname}`;

    // A deleted account's token stays valid until it expires, and the purge
    // only removes what it lists. Writes are refused once the tombstone is
    // down, and a write that raced it is undone after the fact (see
    // `markUserDeleted`), so nothing lands under a prefix nobody will clean.
    if (WRITE_ROUTES.has(route) && (await isUserDeleted(env.BUCKET, uid))) {
      return json({ error: 'This account has been deleted.' }, 410);
    }
    const undoIfDeletedMeanwhile = async (): Promise<Response | null> => {
      if (!(await isUserDeleted(env.BUCKET, uid))) return null;
      await env.BUCKET.delete(objectKey);
      return json({ error: 'This account has been deleted.' }, 410);
    };

    switch (route) {
      case 'PUT /file': {
        // A known length is what lets the body pass through the deadline
        // stream and still reach R2, which needs one for a stream.
        const length = Number(request.headers.get('content-length'));
        if (!Number.isInteger(length) || length < 0) {
          return json({ error: 'Content-Length is required.' }, 411);
        }
        // Bounded: an upload admitted before a deletion must not be able to
        // commit after the deletion's settle window. See upload-deadline.ts.
        const body = (request.body ?? new Blob([]).stream())
          .pipeThrough(deadlineStream(Date.now() + MAX_UPLOAD_MS))
          .pipeThrough(new FixedLengthStream(length));
        try {
          await env.BUCKET.put(objectKey, body, {
            httpMetadata: {
              contentType:
                request.headers.get('content-type') ?? 'application/octet-stream',
            },
          });
        } catch (e) {
          if ((e as Error).name === 'UploadDeadlineExceeded') {
            return json({ error: (e as Error).message }, 408);
          }
          throw e;
        }
        const undone = await undoIfDeletedMeanwhile();
        if (undone) return undone;
        return json({ ok: true, key: objectKey });
      }

      case 'GET /file': {
        const object = await env.BUCKET.get(objectKey);
        if (!object) return json({ error: 'Not found' }, 404);
        const headers = new Headers(CORS_HEADERS);
        object.writeHttpMetadata(headers);
        headers.set('etag', object.httpEtag);
        return new Response(object.body, { headers });
      }

      case 'GET /head': {
        const object = await env.BUCKET.head(objectKey);
        return object
          ? json({ exists: true, size: object.size })
          : json({ exists: false });
      }

      // ---- Multipart upload -------------------------------------------
      case 'POST /multipart/create': {
        const upload = await env.BUCKET.createMultipartUpload(objectKey, {
          httpMetadata: {
            contentType:
              url.searchParams.get('mime') ?? 'application/octet-stream',
          },
        });
        return json({ uploadId: upload.uploadId, key: objectKey });
      }

      case 'PUT /multipart/part': {
        const uploadId = url.searchParams.get('uploadId');
        const partNumber = Number(url.searchParams.get('part'));
        if (!uploadId || !Number.isInteger(partNumber) || partNumber < 1) {
          return json({ error: 'Missing uploadId or part number.' }, 400);
        }
        if (!request.body) return json({ error: 'Empty part.' }, 400);
        const upload = env.BUCKET.resumeMultipartUpload(objectKey, uploadId);
        const part = await upload.uploadPart(
          partNumber,
          await request.arrayBuffer(),
        );
        return json({ partNumber: part.partNumber, etag: part.etag });
      }

      case 'POST /multipart/complete': {
        const uploadId = url.searchParams.get('uploadId');
        if (!uploadId) return json({ error: 'Missing uploadId.' }, 400);
        const body = (await request.json()) as {
          parts?: { partNumber: number; etag: string }[];
        };
        const parts = body.parts ?? [];
        if (parts.length === 0) return json({ error: 'No parts.' }, 400);
        const upload = env.BUCKET.resumeMultipartUpload(objectKey, uploadId);
        await upload.complete(parts);
        const undone = await undoIfDeletedMeanwhile();
        if (undone) return undone;
        return json({ ok: true, key: objectKey });
      }

      case 'POST /multipart/abort': {
        const uploadId = url.searchParams.get('uploadId');
        if (!uploadId) return json({ error: 'Missing uploadId.' }, 400);
        await env.BUCKET.resumeMultipartUpload(objectKey, uploadId).abort();
        return json({ ok: true });
      }

      case 'POST /delete': {
        await env.BUCKET.delete(objectKey);
        return json({ ok: true });
      }

      default:
        return json({ error: 'Not found' }, 404);
    }
  },
};

/** Routes that create objects under the caller's prefix. */
const WRITE_ROUTES = new Set([
  'PUT /file',
  'POST /multipart/create',
  'PUT /multipart/part',
  'POST /multipart/complete',
]);

async function handleAuthRoutes(
  request: Request,
  env: Env,
  url: URL,
): Promise<Response> {
  try {
    return withCors(await handleAuthProxy(request, env, url));
  } catch (e) {
    // Anything thrown here is a broken upstream contract, not a bad password —
    // those come back as 4xx from the proxy itself.
    console.error('auth proxy failed:', e);
    return withCors(json({ error: (e as Error).message }, 502));
  }
}

async function handleUserRoutes(
  request: Request,
  env: Env,
  url: URL,
): Promise<Response> {
  try {
    const route = `${request.method} ${url.pathname}`;

    // Device push tokens. Registered by the app after the user allows
    // notifications, and deleted on sign-out so a shared phone does not keep
    // receiving the previous account's pushes.
    if (route === 'POST /user/devices' || route === 'DELETE /user/devices') {
      const uid = await requireUid(request, env);
      const body = (await request.json()) as {
        token?: string;
        platform?: string;
      };
      const token = body.token?.trim();
      if (!token) return withCors(json({ error: 'Missing token.' }, 400));

      if (request.method === 'DELETE') {
        await deleteDeviceToken(env.BUCKET, uid, token);
        return withCors(json({ ok: true }));
      }

      const platform =
        body.platform === 'ios' || body.platform === 'web'
          ? body.platform
          : 'android';
      await saveDeviceToken(env.BUCKET, uid, token, platform);
      return withCors(json({ ok: true }));
    }

    return withCors(await handleUserTelemetry(request, env, url));
  } catch (e) {
    const message = (e as Error).message;
    const status = message.includes('Authorization') ? 401 : 500;
    return withCors(json({ error: message }, status));
  }
}

async function handleAdminRoutes(
  request: Request,
  env: Env,
  url: URL,
): Promise<Response> {
  try {
    return withCors(await handleAdmin(request, env, url));
  } catch (e) {
    const message = (e as Error).message;
    let status = 500;
    if (message.includes('Authorization')) status = 401;
    // 503, not 403: the admins table could not be read, so this is the
    // service being unable to answer rather than the caller being refused.
    // Reporting it as 403 is what makes a broken RLS policy look like a
    // missing account.
    else if ((e as Error).name === 'AdminCheckUnavailable') status = 503;
    else if (message.includes('Admin access')) status = 403;
    return withCors(json({ error: message }, status));
  }
}

async function handleAiRoutes(
  request: Request,
  env: Env,
  url: URL,
): Promise<Response> {
  try {
    switch (`${request.method} ${url.pathname}`) {
      case 'POST /ai/generate':
        return withCors(await handleAiGenerate(request, env));
      case 'GET /ai/usage':
        return withCors(await handleAiUsage(request, env));
      case 'POST /ai/identification-art':
        return withCors(await handleIdentificationArt(request, env));
      default:
        return withCors(json({ error: 'Not found' }, 404));
    }
  } catch (e) {
    const message = (e as Error).message;
    const status = message.includes('Authorization') ? 401 : 500;
    return withCors(json({ error: message }, status));
  }
}

async function handleBilling(
  request: Request,
  env: Env,
  url: URL,
): Promise<Response> {
  const route = `${request.method} ${url.pathname}`;
  const origin = url.origin;

  try {
    switch (route) {
      case 'GET /billing/config':
        return withCors(
          json({
            paymongo: payMongoConfigured(env),
            wallets: ['card', 'gcash', 'paymaya'],
            methods: ['card', 'gcash', 'paymaya', 'qrph'],
          }),
        );

      case 'GET /billing/return':
        return withCors(await handleBillingReturn(request, env));

      case 'POST /billing/webhook':
        return withCors(await handleBillingWebhook(request, env));

      case 'POST /billing/checkout': {
        const uid = await requireUid(request, env);
        return withCors(
          await handleBillingCheckout(request, env, uid, origin),
        );
      }

      case 'GET /billing/status': {
        const uid = await requireUid(request, env);
        return withCors(
          await handleBillingStatus(
            env,
            uid,
            url.searchParams.get('paymentIntentId'),
          ),
        );
      }

      case 'GET /billing/payments': {
        const uid = await requireUid(request, env);
        return withCors(await handleBillingPayments(env, uid));
      }

      case 'GET /billing/entitlement': {
        const uid = await requireUid(request, env);
        return withCors(await handleBillingEntitlement(env, uid));
      }

      case 'GET /billing/vouchers/validate': {
        const code = url.searchParams.get('code') ?? '';
        return withCors(await handleBillingVoucherValidate(env, code));
      }

      default:
        return withCors(json({ error: 'Not found' }, 404));
    }
  } catch (e) {
    const message = (e as Error).message;
    const status = message.includes('Authorization') ? 401 : 500;
    return withCors(json({ error: message }, status));
  }
}

function stripLeadingSlashes(key: string): string {
  return key.replace(/^\/+/, '');
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS_HEADERS, 'Content-Type': 'application/json' },
  });
}

function withCors(response: Response): Response {
  const headers = new Headers(response.headers);
  for (const [key, value] of Object.entries(CORS_HEADERS)) {
    headers.set(key, value);
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}
