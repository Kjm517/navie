/**
 * POST /ai/identification-art — one illustration for an identification item.
 *
 * Used only to fill a gap: the app asks the PDF's own figures first, and only
 * when the selected pages hold no usable labelled figure does it come here.
 * One call is one picture:
 *
 *   check the answers are in the source text  ->  daily cap  ->  draw (label-
 *   free, from the PDF figure as reference)  ->  look at what was drawn  ->
 *   locate each part *in the generated image*  ->  validate  ->  store in R2
 *
 * Validation catches what can be caught mechanically — writing in the
 * picture, a part that cannot be found, two parts on top of each other, one
 * part drawn twice. It cannot certify that the anatomy is right: a vision
 * model will happily box an organelle an image model invented. That is why
 * nothing generated here reaches a quiz until the student has compared it
 * with the original figure in the app's self-check. A failure is returned
 * with its reasons, and the client retries once with `strict: true` before
 * flagging the item.
 *
 * Free tier only: FLUX.2 klein and Moondream run on the Workers AI daily
 * allowance, and a per-day cap keeps images from eating the allowance the
 * text quizzes need.
 */

import { isUserDeleted } from '../admin-data';
import { requireUid } from '../auth';
import { hashImage } from './cache';
import {
  LOCATOR_NEURONS_PER_CALL,
  base64FromBytes,
  MoondreamLocator,
  WorkersAiImageProvider,
  imageNeurons,
  type ImageProvider,
  type LocatedBox,
  type VisionLocator,
} from './image';
import { AiQuotaError, AiUnavailableError } from './provider';
import { aiSettings } from './router';
import type { GatewayEnv } from './gateway';
import { UsageStore } from './usage';

export const ART_OPERATION = 'identification-image';
const MAX_TARGETS = 6;
const MAX_TERM = 60;
const MAX_SOURCE_CHARS = 4000;
const MAX_REFERENCE_BYTES = 400_000;
const ART_SIZE = 1024;

export interface ArtTarget {
  answer: string;
  synonyms?: string[];
}

interface ArtBody {
  documentId?: string | null;
  concept?: string;
  targets?: ArtTarget[];
  sourceText?: string;
  reference?: { data?: string; mimeType?: string };
  strict?: boolean;
  seed?: number;
}

export interface LocatedTarget {
  answer: string;
  box: LocatedBox;
}

export interface ArtValidation {
  issues: string[];
  located: LocatedTarget[];
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

/** Lower-case words, plurals folded, for "does the source say this". */
export function normalizeTerm(s: string): string {
  return s
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, ' ')
    .trim()
    .split(' ')
    .filter((w) => w && !['the', 'a', 'an', 'of'].includes(w))
    .map((w) => (w.length > 3 && w.endsWith('s') && !w.endsWith('ss') ? w.slice(0, -1) : w))
    .join(' ');
}

/**
 * The answer, or one of its synonyms, appears in the PDF text the question
 * was built from. An answer the source does not state is one the model made
 * up, and a diagram of it would be a picture of a hallucination.
 */
export function answerSupported(target: ArtTarget, sourceText: string): boolean {
  const haystack = ` ${normalizeTerm(sourceText)} `;
  return [target.answer, ...(target.synonyms ?? [])].some((term) => {
    const needle = normalizeTerm(term);
    return needle.length > 0 && haystack.includes(` ${needle} `);
  });
}

/**
 * The prompt. Label-free is the whole point: any text in the picture is either
 * an answer given away or gibberish a student will try to read.
 */
export function buildArtPrompt(args: {
  concept: string;
  targets: ArtTarget[];
  strict: boolean;
  hasReference: boolean;
}): string {
  const parts = args.targets.map((t) => t.answer).join(', ');
  const lines = [
    `A clean, scientifically accurate educational textbook illustration of ${args.concept}.`,
    args.hasReference
      ? 'Redraw the subject of image 0 faithfully: keep its structures, proportions and layout, and only restyle it.'
      : '',
    `Clearly show these parts, each distinct and separated from the others: ${parts}.`,
    'Flat colours, thin dark outlines, plain white background, front view.',
    'No text of any kind: no letters, no numbers, no labels, no captions, no arrows, no leader lines, no watermark.',
  ];
  if (args.strict) {
    lines.push(
      'Draw each listed part exactly once, well apart from the others and large enough to point at.',
      'Do not add any structure that is not listed or not present in the reference.',
      'Absolutely no writing, not even blurry or fake letters.',
    );
  }
  return lines.filter(Boolean).join(' ');
}

function area(b: LocatedBox): number {
  return b.w * b.h;
}

/** Intersection over the smaller box. */
export function boxOverlap(a: LocatedBox, b: LocatedBox): number {
  const w = Math.min(a.x + a.w, b.x + b.w) - Math.max(a.x, b.x);
  const h = Math.min(a.y + a.h, b.y + b.h) - Math.max(a.y, b.y);
  if (w <= 0 || h <= 0) return 0;
  const smaller = Math.min(area(a), area(b));
  return smaller <= 0 ? 0 : (w * h) / smaller;
}

/** Collapses near-duplicate detections of the same thing. */
function distinct(boxes: LocatedBox[]): LocatedBox[] {
  const out: LocatedBox[] = [];
  for (const b of [...boxes].sort((p, q) => area(q) - area(p))) {
    if (!out.some((o) => boxOverlap(o, b) > 0.5)) out.push(b);
  }
  return out;
}

/**
 * Everything that can be checked without a human.
 *
 * Each problem is a reason, worded for the student who will see it in the
 * self-check if the retry fails too.
 */
export function validateArt(args: {
  targets: ArtTarget[];
  boxes: LocatedBox[][];
  textAnswer: string;
}): ArtValidation {
  const issues: string[] = [];
  const located: LocatedTarget[] = [];
  if (/^\s*yes\b/i.test(args.textAnswer)) {
    issues.push('The picture contains writing, which could give answers away.');
  }
  args.targets.forEach((target, i) => {
    const found = distinct(args.boxes[i] ?? []);
    if (found.length === 0) {
      issues.push(`"${target.answer}" could not be found in the picture.`);
      return;
    }
    if (found.length > 1) {
      issues.push(`"${target.answer}" appears ${found.length} times, so a marker would be ambiguous.`);
    }
    const box = found[0];
    if (area(box) > 0.5) {
      issues.push(`"${target.answer}" fills most of the picture, so there is nothing to point at.`);
    }
    if (box.w < 0.012 || box.h < 0.012) {
      issues.push(`"${target.answer}" is too small to point at.`);
    }
    located.push({ answer: target.answer, box });
  });
  for (let i = 0; i < located.length; i++) {
    for (let j = i + 1; j < located.length; j++) {
      if (boxOverlap(located[i].box, located[j].box) > 0.35) {
        issues.push(
          `"${located[i].answer}" and "${located[j].answer}" overlap, so a marker could mean either.`,
        );
      }
    }
  }
  return { issues, located };
}

export const TEXT_CHECK_QUESTION =
  'Is there any readable text, letters, numbers, arrows or label lines anywhere in this image? Answer only yes or no.';

/** What the route needs from the outside world; replaced in tests. */
export interface ArtDeps {
  images: (env: GatewayEnv) => ImageProvider | null;
  locator: (env: GatewayEnv) => VisionLocator | null;
  uid: (request: Request, env: GatewayEnv) => Promise<string>;
  today: () => string;
}

export const defaultArtDeps: ArtDeps = {
  images: (env) => (env.AI ? new WorkersAiImageProvider(env.AI) : null),
  locator: (env) =>
    env.AI ? new MoondreamLocator(env.AI, env.AI_LOCATOR_MODEL || undefined) : null,
  uid: (request, env) => requireUid(request, env),
  today: () => new Date().toISOString().slice(0, 10),
};

interface DayCount {
  total: number;
  users: Record<string, number>;
}

/**
 * Pictures drawn today, app-wide and for this user.
 *
 * Read from the usage ledger when D1 is bound. Without it — the default
 * wrangler.toml leaves D1 commented out — a small JSON counter in R2 keeps the
 * cap. It is not atomic, so two simultaneous requests can both pass at the
 * limit: acceptable for a cap whose purpose is to protect a free allowance,
 * not to bill anyone.
 */
async function countToday(env: GatewayEnv, uid: string, day: string): Promise<{ total: number; mine: number }> {
  if (env.AI_USAGE) {
    const usage = new UsageStore(env.AI_USAGE);
    await usage.ensureSchema();
    const row = await env.AI_USAGE.prepare(
      `SELECT COUNT(*) AS total,
              SUM(CASE WHEN user_id = ? THEN 1 ELSE 0 END) AS mine
         FROM ai_usage
        WHERE operation = ? AND cached = 0
          AND created_at >= datetime('now', 'start of day')`,
    )
      .bind(uid, ART_OPERATION)
      .first<{ total: number; mine: number }>();
    return { total: row?.total ?? 0, mine: row?.mine ?? 0 };
  }
  const object = await env.BUCKET.get(`ai-meta/art-count/${day}.json`);
  const count = object ? ((await object.json()) as DayCount) : { total: 0, users: {} };
  return { total: count.total ?? 0, mine: count.users?.[uid] ?? 0 };
}

async function countOne(env: GatewayEnv, uid: string, day: string): Promise<void> {
  if (env.AI_USAGE) return; // the usage record below is the count
  const key = `ai-meta/art-count/${day}.json`;
  const object = await env.BUCKET.get(key);
  const count = object ? ((await object.json()) as DayCount) : { total: 0, users: {} };
  count.total = (count.total ?? 0) + 1;
  count.users = count.users ?? {};
  count.users[uid] = (count.users[uid] ?? 0) + 1;
  await env.BUCKET.put(key, JSON.stringify(count), {
    httpMetadata: { contentType: 'application/json' },
  });
}

function base64ToBytes(data: string): Uint8Array {
  const bin = atob(data.replace(/^data:[^,]*,/, ''));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function cleanTerm(raw: unknown): string {
  return typeof raw === 'string' ? raw.trim().slice(0, MAX_TERM) : '';
}

export async function handleIdentificationArt(
  request: Request,
  env: GatewayEnv,
  deps: ArtDeps = defaultArtDeps,
): Promise<Response> {
  const uid = await deps.uid(request, env);
  const settings = aiSettings(env);
  if (!settings.imageGeneration) {
    return json({ error: 'Diagram generation is turned off on this server.', disabled: true }, 403);
  }

  let body: ArtBody;
  try {
    body = (await request.json()) as ArtBody;
  } catch {
    return json({ error: 'Body must be JSON.' }, 400);
  }

  const concept = cleanTerm(body.concept);
  const targets: ArtTarget[] = (body.targets ?? [])
    .map((t) => ({
      answer: cleanTerm(t?.answer),
      synonyms: (t?.synonyms ?? []).map(cleanTerm).filter(Boolean).slice(0, 6),
    }))
    .filter((t) => t.answer.length > 0);
  const sourceText = (body.sourceText ?? '').slice(0, MAX_SOURCE_CHARS);
  if (!concept || targets.length === 0) {
    return json({ error: 'A concept and at least one part are required.' }, 400);
  }
  if (targets.length > MAX_TARGETS) {
    return json({ error: `At most ${MAX_TARGETS} parts per picture.` }, 413);
  }
  const unsupported = targets.filter((t) => !answerSupported(t, sourceText));
  if (unsupported.length > 0) {
    // Refused before anything is spent: the source does not name these, so a
    // picture of them would be grounded in nothing.
    return json(
      {
        error: 'Some parts are not named in the source text.',
        unsupported: unsupported.map((t) => t.answer),
      },
      422,
    );
  }

  let reference: { bytes: Uint8Array; mimeType: string } | undefined;
  if (body.reference?.data && body.reference.mimeType) {
    const bytes = base64ToBytes(body.reference.data);
    if (bytes.length > MAX_REFERENCE_BYTES) {
      return json({ error: 'The reference figure is too large (send it under 512 px).' }, 413);
    }
    reference = { bytes, mimeType: body.reference.mimeType };
  }

  const day = deps.today();
  const counts = await countToday(env, uid, day);
  if (counts.total >= settings.imageLimits.perDay) {
    return json(
      {
        error: "Today's diagram allowance for the app is used up. Try again tomorrow.",
        budgetExceeded: true,
      },
      429,
    );
  }
  if (counts.mine >= settings.imageLimits.perUserPerDay) {
    return json(
      {
        error: `Daily limit of ${settings.imageLimits.perUserPerDay} generated diagrams reached. Try again tomorrow.`,
        budgetExceeded: true,
      },
      429,
    );
  }

  const images = deps.images(env);
  const locator = deps.locator(env);
  if (!images || !locator) {
    return json({ error: 'Workers AI is not bound on this server.' }, 503);
  }

  const model = reference ? settings.imageModel : settings.imageModelTextOnly;
  const prompt = buildArtPrompt({
    concept,
    targets,
    strict: body.strict === true,
    hasReference: !!reference,
  });

  let picture;
  try {
    picture = await images.generate(model, {
      prompt,
      reference,
      width: ART_SIZE,
      height: ART_SIZE,
      seed: typeof body.seed === 'number' ? body.seed : undefined,
    });
  } catch (e) {
    const message = e instanceof Error ? e.message : String(e);
    return json({ error: message }, e instanceof AiQuotaError ? 429 : 502);
  }
  // Counted as soon as it is spent, whether or not it passes.
  await countOne(env, uid, day);

  let validation: ArtValidation;
  try {
    const textAnswer = await locator.ask(picture.bytes, picture.mimeType, TEXT_CHECK_QUESTION);
    const boxes: LocatedBox[][] = [];
    for (const target of targets) {
      boxes.push(await locator.detect(picture.bytes, picture.mimeType, target.answer));
    }
    validation = validateArt({ targets, boxes, textAnswer });
  } catch (e) {
    if (e instanceof AiQuotaError || e instanceof AiUnavailableError) {
      // Drawn but not checked: never usable. Reported as a failed attempt so
      // the client flags it rather than showing an unverified picture.
      validation = { issues: ['The picture could not be checked.'], located: [] };
    } else {
      throw e;
    }
  }

  const hash = await hashImage(base64FromBytes(picture.bytes));
  const ext = picture.mimeType === 'image/jpeg' ? 'jpg' : picture.mimeType === 'image/webp' ? 'webp' : 'png';
  const key = `quiz-art/${hash}.${ext}`;
  // Under the user's own prefix, so the existing GET /file serves it and an
  // account purge removes it with everything else.
  if (!(await isUserDeleted(env.BUCKET, uid))) {
    await env.BUCKET.put(`users/${uid}/${key}`, picture.bytes, {
      httpMetadata: { contentType: picture.mimeType },
    });
  }

  const neurons =
    imageNeurons(model, ART_SIZE, ART_SIZE, !!reference) +
    (locator.neurons || (targets.length + 1) * LOCATOR_NEURONS_PER_CALL);
  if (env.AI_USAGE) {
    const usage = new UsageStore(env.AI_USAGE);
    await usage.ensureSchema();
    await usage.record({
      userId: uid,
      documentId: body.documentId ?? null,
      operation: ART_OPERATION,
      provider: picture.provider,
      model: picture.model,
      inputTokens: 0,
      outputTokens: 0,
      images: 1,
      // Inside the Workers AI daily allowance; the cap above keeps it there.
      usd: 0,
      cached: false,
    });
  }

  return json({
    ok: validation.issues.length === 0,
    key,
    mimeType: picture.mimeType,
    width: ART_SIZE,
    height: ART_SIZE,
    targets: validation.located,
    issues: validation.issues,
    model: picture.model,
    neurons,
  });
}

