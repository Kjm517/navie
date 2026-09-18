import { requireUser, type AuthEnv } from './auth';
import { recordAiUsage, submitBugReport, upsertUserHeartbeat } from './admin-data';

/**
 * Optional rate-limit binding, declared in wrangler.toml as
 * [[ratelimits]] with binding = "SIGN_IN_REPORT_LIMIT". Optional so the
 * Worker still builds and runs without it.
 */
interface SignInReportLimitEnv {
  SIGN_IN_REPORT_LIMIT?: {
    limit: (options: { key: string }) => Promise<{ success: boolean }>;
  };
}

export async function handleUserTelemetry(
  request: Request,
  env: AuthEnv & { BUCKET: R2Bucket } & SignInReportLimitEnv,
  url: URL,
): Promise<Response> {
  const route = `${request.method} ${url.pathname}`;

  if (route === 'POST /user/heartbeat') {
    const user = await requireUser(request, env);
    const body = (await request.json()) as {
      displayName?: string;
    };
    const entry = await upsertUserHeartbeat(env.BUCKET, user.uid, {
      email: user.email,
      displayName: body.displayName,
    });
    return json({ ok: true, user: entry });
  }

  if (route === 'POST /user/bug-report') {
    const user = await requireUser(request, env);
    const body = (await request.json()) as {
      category?: string;
      subject?: string;
      description?: string;
      device?: string;
      attachments?: Array<{ name?: string; mime?: string; data?: string }>;
    };
    if (!body.description?.trim()) {
      return json({ error: 'description is required.' }, 400);
    }
    const report = await submitBugReport(env.BUCKET, {
      uid: user.uid,
      email: user.email,
      category: body.category?.trim() || 'other',
      subject: body.subject?.trim() || 'Notably bug report',
      description: body.description,
      device: body.device?.trim() || 'unknown',
      attachments: (body.attachments ?? [])
        .filter((a) => a.data && a.mime)
        .map((a) => ({
          name: a.name ?? 'screenshot',
          mime: a.mime ?? 'image/jpeg',
          data: a.data ?? '',
        })),
    });
    return json({ report });
  }

  // Reports from people who cannot sign in.
  //
  // Unauthenticated by necessity: the whole point is that the sender has no
  // account they can reach. That makes it the one route here anybody on the
  // internet can POST to, so it is deliberately the narrowest: no
  // attachments, hard length caps, and a per-IP limit. Everything lands in
  // the same bug store as an ordinary report, so it shows up in the same
  // admin console rather than a second place nobody remembers to check.
  if (route === 'POST /user/sign-in-report') {
    const ip = request.headers.get('cf-connecting-ip') ?? 'unknown';
    if (!(await allowSignInReport(env, ip))) {
      return json(
        { error: 'Too many reports from here. Try again later.' },
        429,
      );
    }

    let body: { email?: string; description?: string; device?: string };
    try {
      body = (await request.json()) as typeof body;
    } catch {
      return json({ error: 'Invalid JSON.' }, 400);
    }

    const description = (body.description ?? '').trim();
    if (!description) {
      return json({ error: 'description is required.' }, 400);
    }

    // The address is whatever they typed on the sign-in screen. It is a lead
    // for replying, not a verified identity, and is labelled as such below so
    // nobody reading the console mistakes it for a confirmed account.
    const claimedEmail = (body.email ?? '').trim().slice(0, 160);

    const report = await submitBugReport(env.BUCKET, {
      uid: 'signed-out',
      email: claimedEmail || undefined,
      category: 'sign-in',
      subject: 'Cannot sign in',
      description:
        `${description.slice(0, 4000)}\n\n` +
        `--\nSent from the sign-in screen, so this person was not signed in. ` +
        `Address given: ${claimedEmail || '(none)'} — typed by the sender, ` +
        `not verified.`,
      device: (body.device ?? '').trim().slice(0, 200) || 'unknown',
    });
    return json({ report: report.id });
  }

  if (route === 'POST /user/ai-usage') {
    const user = await requireUser(request, env);
    const body = (await request.json()) as {
      feature?: string;
      promptTokens?: number;
      outputTokens?: number;
    };
    const event = await recordAiUsage(env.BUCKET, {
      uid: user.uid,
      feature: body.feature?.trim() || 'quiz',
      promptTokens: Math.max(0, body.promptTokens ?? 0),
      outputTokens: Math.max(0, body.outputTokens ?? 0),
    });
    return json({ ok: true, event });
  }

  return json({ error: 'Not found' }, 404);
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}


/**
 * Per-IP limit for the unauthenticated sign-in report.
 *
 * Uses Cloudflare's rate limiting binding when one is configured. Without it
 * the route still works — a report getting through matters more than a
 * perfect limit — but the binding should be configured in production, because
 * this is the only route here that does not need a token.
 */
async function allowSignInReport(
  env: SignInReportLimitEnv,
  ip: string,
): Promise<boolean> {
  const limiter = env.SIGN_IN_REPORT_LIMIT;
  if (!limiter) return true;
  try {
    const { success } = await limiter.limit({ key: ip });
    return success;
  } catch {
    // A limiter that is itself failing should not silence real reports.
    return true;
  }
}
