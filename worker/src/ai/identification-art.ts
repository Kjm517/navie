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

const DROP_WORDS = new Set(['the', 'a', 'an', 'of']);

const DIACRITICS: Record<string, string> = {
  á: 'a', à: 'a', â: 'a', ä: 'a', ã: 'a', å: 'a', æ: 'ae',
  é: 'e', è: 'e', ê: 'e', ë: 'e', í: 'i', ì: 'i', î: 'i',
  ï: 'i', ó: 'o', ò: 'o', ô: 'o', ö: 'o', õ: 'o', œ: 'oe',
  ú: 'u', ù: 'u', û: 'u', ü: 'u', ñ: 'n', ç: 'c',
};

/** Plural to singular, by the same rules as the app's grader. */
function singular(w: string): string {
  if (w.length <= 3) return w;
  if (w.endsWith('ies') && w.length > 4) return `${w.slice(0, -3)}y`;
  if (w.endsWith('ae') && w.length > 4) return w.slice(0, -1);
  if (/(sses|xes|ches|shes)$/.test(w)) return w.slice(0, -2);
  if (w.endsWith('s') && !w.endsWith('ss') && !w.endsWith('us') && !w.endsWith('is')) {
    return w.slice(0, -1);
  }
  return w;
}

/**
 * Lower-case words, plurals folded, for "does the source say this".
 *
 * A port of `answerTokens` in lib/features/editor/quiz/identification_grading.dart,
 * and it must stay one: the app plans diagrams with its own copy, and a part
 * it accepts as named ("artery" on a page that says "arteries") that this
 * then refuses stops the quiz's diagrams with a 422.
 */
export function normalizeTerm(s: string): string {
  const folded = [...s.toLowerCase().replace(/&/g, ' and ')]
    .map((ch) => DIACRITICS[ch] ?? ch)
    .join('');
  return folded
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim()
    .split(' ')
    .filter((w) => w && !DROP_WORDS.has(w))
    .map(singular)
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
  // Only an explicit "no" passes: an empty or hedged reply is a check that
  // did not happen, not a clean picture.
  if (/^\s*yes\b/i.test(args.textAnswer)) {
    issues.push('The picture contains writing, which could give answers away.');
  } else if (!/^\s*no\s*[.!]?\s*$/i.test(args.textAnswer)) {
    issues.push('Whether the picture contains writing could not be checked.');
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

/** A held slot in today's allowance; released only if nothing was drawn. */
export interface ArtAdmission {
  release: () => Promise<void>;
}

export type AdmissionResult =
  | { admitted: true; admission: ArtAdmission }
  | { admitted: false; reason: 'app' | 'user' | 'busy' };

const ADMISSION_SCHEMA = `CREATE TABLE IF NOT EXISTS ai_art_admissions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id TEXT NOT NULL,
  day TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
)`;

/**
 * Takes one slot of today's diagram allowance *before* any inference starts.
 *
 * The count is its own table rather than a query over `ai_usage`: the generic
 * `/ai/generate` route writes whatever operation label its caller sends, so a
 * caller could otherwise fill the shared diagram cap without drawing anything.
 * Only this route writes here.
 *
 * With D1 the check and the insert are one statement, so two requests at the
 * last slot cannot both get it. Without D1 — the default wrangler.toml leaves
 * it commented out — a JSON counter in R2 is updated by compare-and-swap on
 * its etag, so a concurrent update makes the loser re-read instead of
 * overwriting it.
 */
export async function reserveArtSlot(
  env: GatewayEnv,
  uid: string,
  day: string,
  limits: { perDay: number; perUserPerDay: number },
): Promise<AdmissionResult> {
  if (env.AI_USAGE) {
    const db = env.AI_USAGE;
    await db.prepare(ADMISSION_SCHEMA).run();
    const result = await db
      .prepare(
        `INSERT INTO ai_art_admissions (user_id, day)
         SELECT ?, ?
          WHERE (SELECT COUNT(*) FROM ai_art_admissions WHERE day = ?) < ?
            AND (SELECT COUNT(*) FROM ai_art_admissions WHERE day = ? AND user_id = ?) < ?`,
      )
      .bind(uid, day, day, limits.perDay, day, uid, limits.perUserPerDay)
      .run();
    if ((result.meta?.changes ?? 0) === 0) {
      const row = await db
        .prepare('SELECT COUNT(*) AS total FROM ai_art_admissions WHERE day = ?')
        .bind(day)
        .first<{ total: number }>();
      return { admitted: false, reason: (row?.total ?? 0) >= limits.perDay ? 'app' : 'user' };
    }
    const id = result.meta?.last_row_id;
    return {
      admitted: true,
      admission: {
        release: async () => {
          if (id == null) return;
          await db.prepare('DELETE FROM ai_art_admissions WHERE id = ?').bind(id).run();
        },
      },
    };
  }

  const key = `ai-meta/art-count/${day}.json`;
  let admitted: true | 'app' | 'user' | 'busy' = 'busy';
  for (let check = 0; check < 2; check++) {
    const released = await countReleases(env.BUCKET, day, uid);
    admitted = await adjustR2Count(env.BUCKET, key, uid, (count) => {
      if (count.total - released.total >= limits.perDay) return 'app';
      if ((count.users[uid] ?? 0) - released.mine >= limits.perUserPerDay) return 'user';
      return 1;
    });
    if (admitted === true || admitted === 'busy') break;
    // A release marker may have landed after the first listing. Refresh once
    // before reporting a limit so a just-freed slot can be used immediately.
  }
  if (admitted !== true) return { admitted: false, reason: admitted };
  return {
    admitted: true,
    admission: {
      // A slot is given back by writing its own release marker rather than
      // decrementing the counter: a fresh key cannot lose a compare-and-swap
      // race, so a busy counter can no longer leave a slot taken for a
      // picture that was never drawn. Each marker frees exactly one slot.
      release: async () => {
        await env.BUCKET.put(
          `${releasePrefix(day)}${encodeURIComponent(uid)}/${crypto.randomUUID()}`,
          '1',
        );
      },
    },
  };
}

function releasePrefix(day: string): string {
  return `ai-meta/art-release/${day}/`;
}

/** Slots given back today, app-wide and by [uid]. */
async function countReleases(
  bucket: R2Bucket,
  day: string,
  uid: string,
): Promise<{ total: number; mine: number }> {
  const prefix = releasePrefix(day);
  const mine = `${prefix}${encodeURIComponent(uid)}/`;
  let total = 0;
  let own = 0;
  let cursor: string | undefined;
  // Bounded: a day holds at most a few dozen draws, so a page or two.
  for (let page = 0; page < 10; page++) {
    const listed = await bucket.list({ prefix, cursor });
    for (const o of listed.objects) {
      total++;
      if (o.key.startsWith(mine)) own++;
    }
    if (!listed.truncated) break;
    cursor = listed.cursor;
  }
  return { total, mine: own };
}

const CAS_ATTEMPTS = 8;

/**
 * Read-modify-write of the R2 day counter, retried while another request
 * changed it in between. [decide] returns the change to apply, or the reason
 * to refuse.
 */
async function adjustR2Count(
  bucket: R2Bucket,
  key: string,
  uid: string,
  decide: (count: DayCount) => number | 'app' | 'user',
): Promise<true | 'app' | 'user' | 'busy'> {
  for (let attempt = 0; attempt < CAS_ATTEMPTS; attempt++) {
    const object = await bucket.get(key);
    const raw = object ? ((await object.json()) as Partial<DayCount>) : {};
    const count: DayCount = { total: raw.total ?? 0, users: { ...(raw.users ?? {}) } };
    const delta = decide(count);
    if (typeof delta !== 'number') return delta;
    count.total = Math.max(0, count.total + delta);
    count.users[uid] = Math.max(0, (count.users[uid] ?? 0) + delta);
    const written = await bucket.put(key, JSON.stringify(count), {
      httpMetadata: { contentType: 'application/json' },
      onlyIf: object ? { etagMatches: object.etag } : new Headers({ 'If-None-Match': '*' }),
    });
    if (written) return true;
  }
  return 'busy';
}

/** The whole request body may hold a reference figure, base64-encoded. */
const MAX_BODY_BYTES = 600_000;
/** Base64 of [MAX_REFERENCE_BYTES], plus room for a data: prefix. */
const MAX_REFERENCE_CHARS = Math.ceil(MAX_REFERENCE_BYTES / 3) * 4 + 64;
const MAX_SYNONYMS = 6;

class BadRequest extends Error {
  constructor(
    message: string,
    readonly status = 400,
  ) {
    super(message);
  }
}

/** Reads the body, refusing it as soon as it passes [limit] bytes. */
async function readBoundedText(request: Request, limit: number): Promise<string> {
  const declared = Number(request.headers.get('content-length'));
  if (Number.isFinite(declared) && declared > limit) {
    throw new BadRequest('The request is too large.', 413);
  }
  if (!request.body) return '';
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      throw new BadRequest('The request is too large.', 413);
    }
    chunks.push(value);
  }
  const all = new Uint8Array(size);
  let offset = 0;
  for (const c of chunks) {
    all.set(c, offset);
    offset += c.byteLength;
  }
  return new TextDecoder().decode(all);
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function optional<T>(v: unknown, check: (x: unknown) => x is T, field: string): T | undefined {
  if (v === undefined || v === null) return undefined;
  if (!check(v)) throw new BadRequest(`"${field}" has the wrong type.`);
  return v;
}

const isString = (x: unknown): x is string => typeof x === 'string';
const isBool = (x: unknown): x is boolean => typeof x === 'boolean';
const isNumber = (x: unknown): x is number => typeof x === 'number' && Number.isFinite(x);
const isArray = (x: unknown): x is unknown[] => Array.isArray(x);

/**
 * The parsed body, checked field by field before anything trusts its shape:
 * a well-formed JSON body with the wrong types is the client's error (400),
 * not the Worker's (500). Sizes are checked before any decoding or mapping.
 */
export function parseArtBody(raw: unknown): ArtBody {
  if (!isRecord(raw)) throw new BadRequest('Body must be a JSON object.');
  const targetsRaw = optional(raw.targets, isArray, 'targets') ?? [];
  if (targetsRaw.length > MAX_TARGETS) {
    throw new BadRequest(`At most ${MAX_TARGETS} parts per picture.`, 413);
  }
  const targets: ArtTarget[] = targetsRaw.map((t, i) => {
    if (!isRecord(t)) throw new BadRequest(`"targets[${i}]" must be an object.`);
    const synonyms = optional(t.synonyms, isArray, `targets[${i}].synonyms`) ?? [];
    return {
      answer: optional(t.answer, isString, `targets[${i}].answer`) ?? '',
      synonyms: synonyms.slice(0, MAX_SYNONYMS * 2).filter(isString),
    };
  });
  let reference: ArtBody['reference'];
  const refRaw = optional(raw.reference, isRecord, 'reference');
  if (refRaw) {
    const data = optional(refRaw.data, isString, 'reference.data');
    const mimeType = optional(refRaw.mimeType, isString, 'reference.mimeType');
    if (data && data.length > MAX_REFERENCE_CHARS) {
      throw new BadRequest('The reference figure is too large (send it under 512 px).', 413);
    }
    if (mimeType && !/^image\/(png|jpeg|webp)$/.test(mimeType)) {
      throw new BadRequest('The reference figure must be PNG, JPEG or WebP.');
    }
    reference = { data, mimeType };
  }
  return {
    documentId: optional(raw.documentId, isString, 'documentId') ?? null,
    concept: optional(raw.concept, isString, 'concept'),
    targets,
    sourceText: optional(raw.sourceText, isString, 'sourceText'),
    reference,
    strict: optional(raw.strict, isBool, 'strict'),
    seed: optional(raw.seed, isNumber, 'seed'),
  };
}

function base64ToBytes(data: string): Uint8Array {
  const payload = data.replace(/^data:[^,]*,/, '').replace(/\s+/g, '');
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(payload) || payload.length % 4 === 1) {
    throw new BadRequest('The reference figure is not valid base64.');
  }
  let bin: string;
  try {
    bin = atob(payload);
  } catch {
    throw new BadRequest('The reference figure is not valid base64.');
  }
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function cleanTerm(raw: unknown): string {
  return typeof raw === 'string' ? raw.trim().slice(0, MAX_TERM) : '';
}

const DELETED = { error: 'This account has been deleted.' };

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
  // A deleted account's token stays valid until it expires. Refused here,
  // before it can spend the shared allowance on a picture nobody will keep.
  if (await isUserDeleted(env.BUCKET, uid)) return json(DELETED, 410);

  let body: ArtBody;
  let reference: { bytes: Uint8Array; mimeType: string } | undefined;
  try {
    const text = await readBoundedText(request, MAX_BODY_BYTES);
    let parsed: unknown;
    try {
      parsed = JSON.parse(text);
    } catch {
      throw new BadRequest('Body must be JSON.');
    }
    body = parseArtBody(parsed);
    if (body.reference?.data && body.reference.mimeType) {
      const bytes = base64ToBytes(body.reference.data);
      if (bytes.length > MAX_REFERENCE_BYTES) {
        throw new BadRequest('The reference figure is too large (send it under 512 px).', 413);
      }
      reference = { bytes, mimeType: body.reference.mimeType };
    }
  } catch (e) {
    if (e instanceof BadRequest) return json({ error: e.message }, e.status);
    throw e;
  }

  const concept = cleanTerm(body.concept);
  const targets: ArtTarget[] = (body.targets ?? [])
    .map((t) => ({
      answer: cleanTerm(t.answer),
      synonyms: (t.synonyms ?? []).map(cleanTerm).filter(Boolean).slice(0, MAX_SYNONYMS),
    }))
    .filter((t) => t.answer.length > 0);
  const sourceText = (body.sourceText ?? '').slice(0, MAX_SOURCE_CHARS);
  if (!concept || targets.length === 0) {
    return json({ error: 'A concept and at least one part are required.' }, 400);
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

  const images = deps.images(env);
  const locator = deps.locator(env);
  if (!images || !locator) {
    return json({ error: 'Workers AI is not bound on this server.' }, 503);
  }

  // The slot is held before inference starts, so two requests at the limit
  // cannot both draw, and a draw whose storage later fails still counts.
  const day = deps.today();
  const slot = await reserveArtSlot(env, uid, day, settings.imageLimits);
  if (!slot.admitted) {
    if (slot.reason === 'busy') {
      return json({ error: 'Too many diagrams are being drawn right now. Try again shortly.' }, 503);
    }
    return json(
      {
        error:
          slot.reason === 'app'
            ? "Today's diagram allowance for the app is used up. Try again tomorrow."
            : `Daily limit of ${settings.imageLimits.perUserPerDay} generated diagrams reached. Try again tomorrow.`,
        budgetExceeded: true,
      },
      429,
    );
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
    // Nothing was drawn, so the slot goes back. A failed release is logged,
    // not allowed to replace the provider's error: a 429 must still reach
    // the app as a 429, which is what stops it asking for more diagrams.
    try {
      await slot.admission.release();
    } catch (releaseError) {
      console.error('Diagram slot release failed', releaseError);
    }
    const message = e instanceof Error ? e.message : String(e);
    return json({ error: message }, e instanceof AiQuotaError ? 429 : 502);
  }

  // Recorded as soon as the picture exists: validation or storage failing
  // below does not un-spend it.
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

  // Read after validation: the locator counts the calls it actually made,
  // so a quota stop part-way reports those, not a full set.
  const neurons =
    imageNeurons(model, ART_SIZE, ART_SIZE, !!reference) +
    (locator.neurons || (targets.length + 1) * LOCATOR_NEURONS_PER_CALL);

  const hash = await hashImage(base64FromBytes(picture.bytes));
  const ext = picture.mimeType === 'image/jpeg' ? 'jpg' : picture.mimeType === 'image/webp' ? 'webp' : 'png';
  const key = `quiz-art/${hash}.${ext}`;
  // Under the user's own prefix, so the existing GET /file serves it and an
  // account purge removes it with everything else. A deletion that landed
  // during inference is refused rather than answered with a key that was
  // never stored, and one that raced the write has the write undone, as the
  // file routes do.
  const objectKey = `users/${uid}/${key}`;
  if (await isUserDeleted(env.BUCKET, uid)) return json(DELETED, 410);
  await env.BUCKET.put(objectKey, picture.bytes, {
    httpMetadata: { contentType: picture.mimeType },
  });
  if (await isUserDeleted(env.BUCKET, uid)) {
    await env.BUCKET.delete(objectKey);
    return json(DELETED, 410);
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
