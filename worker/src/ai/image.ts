/**
 * Image generation and image analysis, behind the same kind of seam as
 * `AiProvider`.
 *
 * Kept apart from the text providers because the shapes differ: an image model
 * returns bytes and is billed per tile and step, and a locator returns boxes.
 * Only free-tier models are wired: the budget for this app is the Workers AI
 * daily allowance and nothing else (see docs/identification.md).
 */

import { AiQuotaError, AiUnavailableError } from './provider';

export interface ImageRequest {
  prompt: string;
  /** A reference picture, under 512x512 — the PDF's own figure. */
  reference?: { bytes: Uint8Array; mimeType: string };
  width: number;
  height: number;
  seed?: number;
}

export interface ImageResult {
  bytes: Uint8Array;
  mimeType: string;
  model: string;
  provider: string;
  /** Estimated Workers AI neurons spent, for the daily cap. */
  neurons: number;
}

export interface ImageProvider {
  readonly name: string;
  generate(model: string, request: ImageRequest): Promise<ImageResult>;
}

/** A box in 0–1 image space. */
export interface LocatedBox {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface VisionLocator {
  readonly name: string;
  /** Every instance of [target] the model can find. */
  detect(image: Uint8Array, mimeType: string, target: string): Promise<LocatedBox[]>;
  /** A short free-text answer about the image. */
  ask(image: Uint8Array, mimeType: string, question: string): Promise<string>;
  /** Neurons spent so far by this instance (estimated). */
  readonly neurons: number;
}

type AiBinding = { run: (model: string, input: unknown) => Promise<unknown> };

/** Tiles of 512x512 an image of this size is billed as. */
export function tiles(width: number, height: number): number {
  return Math.ceil(width / 512) * Math.ceil(height / 512);
}

/**
 * Neurons an image call costs, from the published per-model rates.
 *
 * Rounded up. An unknown model is costed high so the daily cap errs on the
 * side of stopping early.
 */
export function imageNeurons(
  model: string,
  width: number,
  height: number,
  hasReference: boolean,
): number {
  const out = tiles(width, height);
  const id = model.replace(/^free\//, '');
  switch (id) {
    case '@cf/black-forest-labs/flux-1-schnell':
      // 4.80 per tile + 9.60 per step, 4 steps.
      return Math.ceil(out * 4.8 + 4 * 9.6);
    case '@cf/black-forest-labs/flux-2-klein-4b':
      // 5.37 per input tile + 26.05 per output tile; the reference is < 512².
      return Math.ceil(out * 26.05 + (hasReference ? 5.37 : 0));
    default:
      return 1500;
  }
}

/** Rough neurons for one moondream call on a ~1 MP image. */
export const LOCATOR_NEURONS_PER_CALL = 40;

function bytesFromBase64(data: string): Uint8Array {
  const clean = data.replace(/^data:[^,]*,/, '');
  const bin = atob(clean);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function base64FromBytes(bytes: Uint8Array): string {
  let bin = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

/** PNG and JPEG are told apart by their first bytes, not by what we hoped. */
export function sniffMime(bytes: Uint8Array): string {
  if (bytes[0] === 0x89 && bytes[1] === 0x50) return 'image/png';
  if (bytes[0] === 0xff && bytes[1] === 0xd8) return 'image/jpeg';
  if (bytes[0] === 0x52 && bytes[1] === 0x49) return 'image/webp';
  return 'image/png';
}

async function readAll(stream: ReadableStream<Uint8Array>): Promise<Uint8Array> {
  const reader = stream.getReader();
  const parts: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    parts.push(value);
    total += value.length;
  }
  const out = new Uint8Array(total);
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

/** The binding answers with base64, raw bytes or a stream depending on model. */
export async function imageBytesFrom(out: unknown): Promise<Uint8Array> {
  if (out instanceof Uint8Array) return out;
  if (out instanceof ArrayBuffer) return new Uint8Array(out);
  if (out instanceof ReadableStream) return readAll(out as ReadableStream<Uint8Array>);
  const image = (out as { image?: unknown })?.image;
  if (typeof image === 'string' && image.length > 0) return bytesFromBase64(image);
  if (image instanceof Uint8Array) return image;
  throw new AiUnavailableError('The image model returned no image.');
}

function rethrow(e: unknown): never {
  const message = e instanceof Error ? e.message : String(e);
  if (/quota|limit|429|neuron|capacity|3040/i.test(message)) {
    throw new AiQuotaError(message);
  }
  throw new AiUnavailableError(message);
}

/**
 * Workers AI text-to-image.
 *
 * FLUX.2 klein takes multipart form data and accepts a reference picture,
 * which is the only free way to draw *from* the PDF's figure. FLUX.1 schnell
 * takes JSON and a prompt alone; it is the fallback when there is no
 * reference to give.
 */
export class WorkersAiImageProvider implements ImageProvider {
  readonly name = 'workers-ai';
  constructor(private readonly binding: AiBinding) {}

  async generate(model: string, request: ImageRequest): Promise<ImageResult> {
    const id = model.replace(/^free\//, '');
    let out: unknown;
    try {
      if (id.includes('flux-2')) {
        const form = new FormData();
        form.append('prompt', request.prompt);
        form.append('width', String(request.width));
        form.append('height', String(request.height));
        if (request.seed !== undefined) form.append('seed', String(request.seed));
        if (request.reference) {
          form.append(
            'input_image_0',
            new Blob([request.reference.bytes], { type: request.reference.mimeType }),
            'reference',
          );
        }
        const body = new Response(form);
        out = await this.binding.run(id, {
          multipart: {
            body: body.body,
            contentType: body.headers.get('content-type'),
          },
        });
      } else {
        out = await this.binding.run(id, {
          prompt: request.prompt,
          steps: 4,
          ...(request.seed !== undefined ? { seed: request.seed } : {}),
        });
      }
    } catch (e) {
      rethrow(e);
    }
    const bytes = await imageBytesFrom(out);
    return {
      bytes,
      mimeType: sniffMime(bytes),
      model,
      provider: this.name,
      neurons: imageNeurons(model, request.width, request.height, !!request.reference),
    };
  }
}

/** Moondream's boxes come as corner coordinates in 0–1. */
interface MoondreamObject {
  x_min?: number;
  y_min?: number;
  x_max?: number;
  y_max?: number;
}

export function boxesFromMoondream(objects: unknown): LocatedBox[] {
  if (!Array.isArray(objects)) return [];
  const out: LocatedBox[] = [];
  for (const raw of objects as MoondreamObject[]) {
    const { x_min, y_min, x_max, y_max } = raw ?? {};
    if (
      typeof x_min !== 'number' ||
      typeof y_min !== 'number' ||
      typeof x_max !== 'number' ||
      typeof y_max !== 'number'
    ) {
      continue;
    }
    const x = Math.max(0, Math.min(1, x_min));
    const y = Math.max(0, Math.min(1, y_min));
    const w = Math.max(0, Math.min(1, x_max) - x);
    const h = Math.max(0, Math.min(1, y_max) - y);
    if (w > 0 && h > 0) out.push({ x, y, w, h });
  }
  return out;
}

/**
 * Moondream 3.1 on Workers AI: `detect` returns boxes for a phrase, which is
 * exactly "find the mitochondrion in this picture" — and it runs on the
 * generated image itself, never on the PDF's coordinates.
 */
export class MoondreamLocator implements VisionLocator {
  readonly name = 'moondream';
  private spent = 0;
  constructor(
    private readonly binding: AiBinding,
    private readonly model = '@cf/moondream/moondream3.1-9B-A2B',
  ) {}

  get neurons(): number {
    return this.spent;
  }

  private async run(input: Record<string, unknown>): Promise<Record<string, unknown>> {
    this.spent += LOCATOR_NEURONS_PER_CALL;
    try {
      const out = await this.binding.run(this.model.replace(/^free\//, ''), input);
      return (out ?? {}) as Record<string, unknown>;
    } catch (e) {
      rethrow(e);
    }
  }

  async detect(image: Uint8Array, mimeType: string, target: string): Promise<LocatedBox[]> {
    const out = await this.run({
      task: 'detect',
      image: `data:${mimeType};base64,${base64FromBytes(image)}`,
      target,
      max_objects: 8,
    });
    return boxesFromMoondream(out.objects);
  }

  async ask(image: Uint8Array, mimeType: string, question: string): Promise<string> {
    const out = await this.run({
      task: 'query',
      image: `data:${mimeType};base64,${base64FromBytes(image)}`,
      question,
      reasoning: false,
      max_tokens: 32,
      temperature: 0,
    });
    return typeof out.answer === 'string' ? out.answer : '';
  }
}
