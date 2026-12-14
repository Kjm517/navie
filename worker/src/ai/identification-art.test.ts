import { describe, expect, it } from 'vitest';

import {
  ART_OPERATION,
  answerSupported,
  boxOverlap,
  buildArtPrompt,
  handleIdentificationArt,
  normalizeTerm,
  parseArtBody,
  validateArt,
  type ArtDeps,
} from './identification-art';
import {
  boxesFromMoondream,
  imageBytesFrom,
  imageNeurons,
  sniffMime,
  type ImageProvider,
  type LocatedBox,
  type VisionLocator,
} from './image';
import type { GatewayEnv } from './gateway';
import { AiQuotaError } from './provider';
import { markUserDeleted } from '../admin-data';

const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);

/** An R2 stand-in with etags and conditional puts, like the real one. */
function fakeBucket() {
  const store = new Map<string, Uint8Array | string>();
  const etags = new Map<string, string>();
  let version = 0;
  const bucket = {
    head: async (key: string) => (store.has(key) ? {} : null),
    get: async (key: string) => {
      if (!store.has(key)) return null;
      const v = store.get(key)!;
      return {
        etag: etags.get(key),
        json: async () => JSON.parse(typeof v === 'string' ? v : new TextDecoder().decode(v)),
      };
    },
    put: async (
      key: string,
      body: Uint8Array | string,
      options?: { onlyIf?: { etagMatches?: string } | Headers },
    ) => {
      // Yield, so concurrent requests interleave between read and write;
      // the condition is then checked and applied in one step, as R2 does.
      await Promise.resolve();
      const cond = options?.onlyIf;
      if (cond instanceof Headers) {
        if (cond.get('If-None-Match') === '*' && store.has(key)) return null;
      } else if (cond?.etagMatches !== undefined && etags.get(key) !== cond.etagMatches) {
        return null;
      }
      store.set(key, body);
      etags.set(key, `v${++version}`);
      return {};
    },
    delete: async (key: string) => {
      store.delete(key);
      etags.delete(key);
    },
    list: async (options?: { prefix?: string }) => ({
      objects: [...store.keys()]
        .filter((k) => k.startsWith(options?.prefix ?? ''))
        .map((key) => ({ key })),
      truncated: false,
    }),
  } as unknown as R2Bucket;
  return { store, bucket };
}

function env(bucket: R2Bucket, extra: Partial<GatewayEnv> = {}): GatewayEnv {
  return {
    BUCKET: bucket,
    NEON_AUTH_BASE_URL: 'https://auth.example',
    ENABLE_IMAGE_GENERATION: 'true',
    ...extra,
  } as GatewayEnv;
}

class FakeImages implements ImageProvider {
  readonly name = 'workers-ai';
  calls: { model: string; prompt: string; reference: boolean }[] = [];
  async generate(model: string, request: Parameters<ImageProvider['generate']>[1]) {
    this.calls.push({ model, prompt: request.prompt, reference: !!request.reference });
    return { bytes: PNG, mimeType: 'image/png', model, provider: this.name, neurons: 110 };
  }
}

class FakeLocator implements VisionLocator {
  readonly name = 'fake';
  neurons = 0;
  constructor(
    private readonly boxes: Record<string, LocatedBox[]>,
    private readonly text = 'no',
  ) {}
  async detect(_i: Uint8Array, _m: string, target: string) {
    this.neurons += 40;
    return this.boxes[target] ?? [];
  }
  async ask() {
    this.neurons += 40;
    return this.text;
  }
}

function deps(images: ImageProvider, locator: VisionLocator, day = '2026-12-09'): ArtDeps {
  return {
    images: () => images,
    locator: () => locator,
    uid: async () => 'user-1',
    today: () => day,
  };
}

const SOURCE =
  'The mitochondrion makes ATP. The nucleus holds DNA. Ribosomes build proteins.';

function request(body: unknown): Request {
  return new Request('https://w/ai/identification-art', {
    method: 'POST',
    body: JSON.stringify(body),
  });
}

describe('answerSupported', () => {
  it('accepts an answer the source states, plural-tolerant', () => {
    expect(answerSupported({ answer: 'Ribosome' }, SOURCE)).toBe(true);
    expect(answerSupported({ answer: 'mitochondrion' }, SOURCE)).toBe(true);
  });

  it('refuses an answer the source never mentions', () => {
    expect(answerSupported({ answer: 'Golgi apparatus' }, SOURCE)).toBe(false);
  });

  it('accepts when only a synonym is in the source', () => {
    expect(
      answerSupported({ answer: 'Cell nucleus', synonyms: ['nucleus'] }, SOURCE),
    ).toBe(true);
  });

  it('matches whole words, not fragments', () => {
    expect(answerSupported({ answer: 'ion' }, SOURCE)).toBe(false);
  });
});

describe('normalizeTerm', () => {
  // The same cases as `answerTokens` in the app (test/identification_test.dart):
  // the two must agree, or a part the app plans is refused here.
  it('folds plurals the way the app does', () => {
    expect(normalizeTerm('arteries')).toBe('artery');
    expect(normalizeTerm('artery')).toBe('artery');
    expect(normalizeTerm('Vertebrae')).toBe('vertebra');
    expect(normalizeTerm('nuclei')).toBe('nuclei');
    expect(normalizeTerm('villus')).toBe('villus');
    expect(normalizeTerm('pelvis')).toBe('pelvis');
    expect(normalizeTerm('glasses')).toBe('glass');
  });

  it('keeps letters that tell labels apart, and folds accents', () => {
    expect(normalizeTerm('α cells')).toBe('α cell');
    expect(normalizeTerm('β cells')).not.toBe(normalizeTerm('α cells'));
    expect(normalizeTerm('Gólgi body')).toBe('golgi body');
  });

  it('accepts a part the source names only in the plural', () => {
    expect(answerSupported({ answer: 'artery' }, 'Blood leaves through the arteries.')).toBe(true);
  });
});

describe('parseArtBody', () => {
  it('refuses wrong types as a client error, not a crash', () => {
    expect(() => parseArtBody({ concept: 'a cell', targets: 'nucleus' })).toThrow(/wrong type/);
    expect(() => parseArtBody({ targets: [42] })).toThrow(/must be an object/);
    expect(() => parseArtBody([])).toThrow(/JSON object/);
  });

  it('refuses too many parts before mapping them', () => {
    const targets = Array.from({ length: 7 }, (_, i) => ({ answer: `p${i}` }));
    expect(() => parseArtBody({ concept: 'x', targets })).toThrow(/At most/);
  });

  it('refuses an oversized reference before decoding it', () => {
    const data = 'A'.repeat(600_000);
    expect(() => parseArtBody({ reference: { data, mimeType: 'image/png' } })).toThrow(/too large/);
  });
});

describe('buildArtPrompt', () => {
  const targets = [{ answer: 'nucleus' }, { answer: 'mitochondrion' }];

  it('always forbids text, labels and arrows', () => {
    const p = buildArtPrompt({ concept: 'an animal cell', targets, strict: false, hasReference: false });
    expect(p).toMatch(/No text of any kind/);
    expect(p).toMatch(/no labels/);
    expect(p).toMatch(/no arrows/);
    expect(p).toContain('nucleus, mitochondrion');
  });

  it('asks for a faithful redraw only when there is a reference', () => {
    expect(
      buildArtPrompt({ concept: 'x', targets, strict: false, hasReference: true }),
    ).toMatch(/image 0/);
    expect(
      buildArtPrompt({ concept: 'x', targets, strict: false, hasReference: false }),
    ).not.toMatch(/image 0/);
  });

  it('the strict retry adds rules rather than replacing them', () => {
    const loose = buildArtPrompt({ concept: 'x', targets, strict: false, hasReference: false });
    const strict = buildArtPrompt({ concept: 'x', targets, strict: true, hasReference: false });
    expect(strict.startsWith(loose)).toBe(true);
    expect(strict).toMatch(/exactly once/);
  });
});

describe('validateArt', () => {
  const a: LocatedBox = { x: 0.1, y: 0.1, w: 0.2, h: 0.2 };
  const b: LocatedBox = { x: 0.6, y: 0.6, w: 0.2, h: 0.2 };

  it('passes distinct, well-sized parts in a text-free picture', () => {
    const v = validateArt({
      targets: [{ answer: 'nucleus' }, { answer: 'mitochondrion' }],
      boxes: [[a], [b]],
      textAnswer: 'No.',
    });
    expect(v.issues).toEqual([]);
    expect(v.located.map((l) => l.answer)).toEqual(['nucleus', 'mitochondrion']);
  });

  it('treats an empty or hedged writing check as a failed check', () => {
    for (const textAnswer of ['', 'I cannot tell.', 'maybe', 'No idea.', 'no, but maybe']) {
      const v = validateArt({ targets: [{ answer: 'nucleus' }], boxes: [[a]], textAnswer });
      expect(v.issues.join(' ')).toMatch(/could not be checked/);
    }
  });

  it('passes a plain "no", with or without punctuation', () => {
    for (const textAnswer of ['no', 'No.', ' NO! ']) {
      expect(validateArt({ targets: [{ answer: 'nucleus' }], boxes: [[a]], textAnswer }).issues).toEqual([]);
    }
  });

  it('flags writing in the picture', () => {
    const v = validateArt({ targets: [{ answer: 'nucleus' }], boxes: [[a]], textAnswer: 'Yes, there are labels.' });
    expect(v.issues.join(' ')).toMatch(/writing/);
  });

  it('flags a part that cannot be found', () => {
    const v = validateArt({ targets: [{ answer: 'nucleus' }], boxes: [[]], textAnswer: 'no' });
    expect(v.issues.join(' ')).toMatch(/could not be found/);
    expect(v.located).toEqual([]);
  });

  it('flags overlapping parts as ambiguous', () => {
    const overlapping: LocatedBox = { x: 0.15, y: 0.15, w: 0.2, h: 0.2 };
    const v = validateArt({
      targets: [{ answer: 'nucleus' }, { answer: 'nucleolus' }],
      boxes: [[a], [overlapping]],
      textAnswer: 'no',
    });
    expect(v.issues.join(' ')).toMatch(/overlap/);
  });

  it('flags a part drawn more than once, but not a duplicate detection', () => {
    const twice = validateArt({ targets: [{ answer: 'nucleus' }], boxes: [[a, b]], textAnswer: 'no' });
    expect(twice.issues.join(' ')).toMatch(/appears 2 times/);
    const sameThing = validateArt({
      targets: [{ answer: 'nucleus' }],
      boxes: [[a, { ...a, x: 0.11 }]],
      textAnswer: 'no',
    });
    expect(sameThing.issues).toEqual([]);
  });

  it('flags a part that fills the picture', () => {
    const v = validateArt({
      targets: [{ answer: 'cell' }],
      boxes: [[{ x: 0, y: 0, w: 0.95, h: 0.9 }]],
      textAnswer: 'no',
    });
    expect(v.issues.join(' ')).toMatch(/fills most/);
  });
});

describe('image helpers', () => {
  it('overlap is measured against the smaller box', () => {
    expect(boxOverlap({ x: 0, y: 0, w: 1, h: 1 }, { x: 0.1, y: 0.1, w: 0.1, h: 0.1 })).toBeCloseTo(1);
    expect(boxOverlap({ x: 0, y: 0, w: 0.1, h: 0.1 }, { x: 0.5, y: 0.5, w: 0.1, h: 0.1 })).toBe(0);
  });

  it('converts Moondream corners to boxes and drops malformed ones', () => {
    expect(
      boxesFromMoondream([
        { x_min: 0.1, y_min: 0.2, x_max: 0.3, y_max: 0.5 },
        { x_min: 'a' },
        { x_min: 0.5, y_min: 0.5, x_max: 0.4, y_max: 0.6 },
      ]),
    ).toEqual([{ x: 0.1, y: 0.2, w: expect.closeTo(0.2), h: expect.closeTo(0.3) }]);
    expect(boxesFromMoondream(null)).toEqual([]);
  });

  it('costs images from the published neuron rates', () => {
    // 4 output tiles * 26.05 + one input tile.
    expect(imageNeurons('free/@cf/black-forest-labs/flux-2-klein-4b', 1024, 1024, true)).toBe(110);
    // 4 tiles * 4.8 + 4 steps * 9.6.
    expect(imageNeurons('free/@cf/black-forest-labs/flux-1-schnell', 1024, 1024, false)).toBe(58);
    expect(imageNeurons('something-new', 1024, 1024, false)).toBeGreaterThan(1000);
  });

  it('reads base64 and raw image responses, and sniffs the format', async () => {
    expect(await imageBytesFrom({ image: btoa('\x89PNG') })).toEqual(
      new Uint8Array([0x89, 0x50, 0x4e, 0x47]),
    );
    expect(await imageBytesFrom(PNG)).toBe(PNG);
    await expect(imageBytesFrom({})).rejects.toThrow();
    expect(sniffMime(PNG)).toBe('image/png');
    expect(sniffMime(new Uint8Array([0xff, 0xd8, 0]))).toBe('image/jpeg');
  });
});

describe('handleIdentificationArt', () => {
  const body = {
    concept: 'an animal cell',
    targets: [{ answer: 'nucleus' }, { answer: 'mitochondrion' }],
    sourceText: SOURCE,
  };
  const boxes = {
    nucleus: [{ x: 0.4, y: 0.4, w: 0.2, h: 0.2 }],
    mitochondrion: [{ x: 0.05, y: 0.7, w: 0.15, h: 0.1 }],
  };

  it('is refused when image generation is off', async () => {
    const { bucket } = fakeBucket();
    const res = await handleIdentificationArt(
      request(body),
      env(bucket, { ENABLE_IMAGE_GENERATION: 'false' }),
      deps(new FakeImages(), new FakeLocator(boxes)),
    );
    expect(res.status).toBe(403);
  });

  it('refuses parts the source does not name, before spending anything', async () => {
    const { bucket } = fakeBucket();
    const images = new FakeImages();
    const res = await handleIdentificationArt(
      request({ ...body, targets: [{ answer: 'Golgi apparatus' }] }),
      env(bucket),
      deps(images, new FakeLocator(boxes)),
    );
    expect(res.status).toBe(422);
    expect(images.calls).toEqual([]);
  });

  it('draws, locates, validates and stores under the user prefix', async () => {
    const { bucket, store } = fakeBucket();
    const images = new FakeImages();
    const res = await handleIdentificationArt(request(body), env(bucket), deps(images, new FakeLocator(boxes)));
    expect(res.status).toBe(200);
    const out = (await res.json()) as {
      ok: boolean;
      key: string;
      targets: { answer: string; box: LocatedBox }[];
      issues: string[];
    };
    expect(out.ok).toBe(true);
    expect(out.issues).toEqual([]);
    expect(out.key).toMatch(/^quiz-art\/[0-9a-f]+\.png$/);
    expect(store.has(`users/user-1/${out.key}`)).toBe(true);
    expect(out.targets.map((t) => t.answer)).toEqual(['nucleus', 'mitochondrion']);
    // No reference sent, so the text-only model is used.
    expect(images.calls[0].model).toMatch(/flux-1-schnell/);
  });

  it('uses the reference model when the PDF figure is sent', async () => {
    const { bucket } = fakeBucket();
    const images = new FakeImages();
    await handleIdentificationArt(
      request({ ...body, reference: { data: btoa('\x89PNG'), mimeType: 'image/png' } }),
      env(bucket),
      deps(images, new FakeLocator(boxes)),
    );
    expect(images.calls[0].model).toMatch(/flux-2-klein/);
    expect(images.calls[0].reference).toBe(true);
  });

  it('reports a failed check instead of passing it off', async () => {
    const { bucket } = fakeBucket();
    const res = await handleIdentificationArt(
      request(body),
      env(bucket),
      deps(new FakeImages(), new FakeLocator(boxes, 'yes')),
    );
    const out = (await res.json()) as { ok: boolean; issues: string[] };
    expect(out.ok).toBe(false);
    expect(out.issues.join(' ')).toMatch(/writing/);
  });

  it('stops at the daily cap, counted in R2 without D1', async () => {
    const { bucket } = fakeBucket();
    const e = env(bucket, { MAX_IMAGE_GENERATIONS_PER_USER: '2' });
    const d = deps(new FakeImages(), new FakeLocator(boxes));
    expect((await handleIdentificationArt(request(body), e, d)).status).toBe(200);
    expect((await handleIdentificationArt(request(body), e, d)).status).toBe(200);
    expect((await handleIdentificationArt(request(body), e, d)).status).toBe(429);
    // A new day resets it.
    const tomorrow = deps(new FakeImages(), new FakeLocator(boxes), '2026-12-10');
    expect((await handleIdentificationArt(request(body), e, tomorrow)).status).toBe(200);
  });

  it('returns 400 for a malformed body or reference, not 500', async () => {
    const { bucket } = fakeBucket();
    const d = deps(new FakeImages(), new FakeLocator(boxes));
    expect((await handleIdentificationArt(request({ ...body, targets: 'x' }), env(bucket), d)).status).toBe(400);
    expect(
      (
        await handleIdentificationArt(
          request({ ...body, reference: { data: '***not base64***', mimeType: 'image/png' } }),
          env(bucket),
          d,
        )
      ).status,
    ).toBe(400);
  });

  it('refuses a deleted account before drawing anything', async () => {
    const { bucket, store } = fakeBucket();
    await markUserDeleted(bucket, 'user-1');
    const images = new FakeImages();
    const res = await handleIdentificationArt(request(body), env(bucket), deps(images, new FakeLocator(boxes)));
    expect(res.status).toBe(410);
    expect(images.calls).toEqual([]);
    expect([...store.keys()].some((k) => k.startsWith('users/'))).toBe(false);
  });

  it('two requests at the last slot cannot both draw', async () => {
    const { bucket } = fakeBucket();
    const e = env(bucket, { MAX_IMAGE_GENERATIONS_PER_USER: '1' });
    const images = new FakeImages();
    const d = deps(images, new FakeLocator(boxes));
    const [a, b] = await Promise.all([
      handleIdentificationArt(request(body), e, d),
      handleIdentificationArt(request(body), e, d),
    ]);
    expect([a.status, b.status].sort()).toEqual([200, 429]);
    expect(images.calls.length).toBe(1);
  });

  it('gives the slot back when nothing was drawn', async () => {
    const { bucket, store } = fakeBucket();
    const e = env(bucket, { MAX_IMAGE_GENERATIONS_PER_USER: '1' });
    const failing: ImageProvider = {
      name: 'workers-ai',
      generate: async () => {
        throw new Error('model unavailable');
      },
    };
    expect((await handleIdentificationArt(request(body), e, deps(failing, new FakeLocator(boxes)))).status).toBe(502);
    // Given back even though the counter itself was never rewritten.
    expect([...store.keys()].some((k) => k.startsWith('ai-meta/art-release/'))).toBe(true);
    expect(
      (await handleIdentificationArt(request(body), e, deps(new FakeImages(), new FakeLocator(boxes)))).status,
    ).toBe(200);
  });

  it('keeps a quota refusal a 429 even if giving the slot back fails', async () => {
    const { bucket } = fakeBucket();
    const broken = {
      ...bucket,
      head: bucket.head,
      get: bucket.get,
      list: bucket.list,
      delete: bucket.delete,
      put: async (key: string, ...rest: unknown[]) => {
        if (key.startsWith('ai-meta/art-release/')) throw new Error('R2 down');
        return (bucket.put as (...a: unknown[]) => unknown)(key, ...rest);
      },
    } as unknown as R2Bucket;
    const quota: ImageProvider = {
      name: 'workers-ai',
      generate: async () => {
        throw new AiQuotaError('daily allowance used');
      },
    };
    const res = await handleIdentificationArt(request(body), env(broken), deps(quota, new FakeLocator(boxes)));
    expect(res.status).toBe(429);
  });

  it('labels its ledger rows with their own operation', () => {
    expect(ART_OPERATION).toBe('identification-image');
  });
});
