import { describe, expect, it } from 'vitest';

import {
  MAX_PENDING_PURGES_LISTED,
  SETTLE_WINDOW_MS,
  clearPendingPurge,
  finishSettledPurges,
  settlePendingPurge,
  isUserDeleted,
  listPendingPurges,
  listUsers,
  markPendingPurge,
  markUserDeleted,
  unmarkUserDeleted,
} from './admin-data';

/**
 * Just enough R2 for the marker helpers: get / head / put / delete / list,
 * with `If-None-Match: *` honoured the way R2 does -- a null result and no
 * write when the key exists.
 */
class FakeBucket {
  readonly store = new Map<string, string>();
  readonly meta = new Map<string, Record<string, string>>();
  readonly etags = new Map<string, string>();
  gets = 0;
  private version = 0;

  async put(
    key: string,
    value: string,
    opts?: {
      onlyIf?: Headers | { etagMatches?: string };
      customMetadata?: Record<string, string>;
    },
  ): Promise<object | null> {
    const onlyIf = opts?.onlyIf;
    if (onlyIf instanceof Headers) {
      if (onlyIf.get('If-None-Match') === '*' && this.store.has(key)) return null;
    } else if (onlyIf?.etagMatches !== undefined) {
      if (this.etags.get(key) !== onlyIf.etagMatches) return null;
    }
    // R2's limit, which a long display name used to exceed.
    if (opts?.customMetadata) {
      const size = Object.entries(opts.customMetadata).reduce(
        (n, [k, v]) => n + k.length + v.length,
        0,
      );
      if (size > 8192) throw new Error('metadata too large');
    }
    this.store.set(key, value);
    this.etags.set(key, `e${++this.version}`);
    if (opts?.customMetadata) this.meta.set(key, opts.customMetadata);
    else this.meta.delete(key);
    return {};
  }

  async head(key: string): Promise<object | null> {
    return this.store.has(key) ? {} : null;
  }

  async get(
    key: string,
  ): Promise<{ text(): Promise<string>; etag?: string } | null> {
    this.gets += 1;
    const value = this.store.get(key);
    if (value === undefined) return null;
    return { text: async () => value, etag: this.etags.get(key) };
  }

  async delete(key: string): Promise<void> {
    this.store.delete(key);
    this.meta.delete(key);
    this.etags.delete(key);
  }

  async list(opts: {
    prefix: string;
    limit?: number;
    cursor?: string;
    include?: string[];
  }) {
    const all = [...this.store.keys()]
      .filter((k) => k.startsWith(opts.prefix))
      .sort();
    const start = opts.cursor ? Number(opts.cursor) : 0;
    const end = start + (opts.limit ?? 1000);
    const withMeta = opts.include?.includes('customMetadata') ?? false;
    return {
      objects: all.slice(start, end).map((key) => ({
        key,
        customMetadata: withMeta ? this.meta.get(key) : undefined,
      })),
      truncated: end < all.length,
      cursor: String(end),
    };
  }
}

const actor = { uid: 'admin_1' };

/**
 * Deleting an account removes the identity and the rows in two calls. The
 * marker is the durable record that the second has not been confirmed, so a
 * lost response or a closed console cannot leave personal data behind with
 * nothing pointing at it.
 */
describe('pending purge markers', () => {
  it('keeps the contact details the first attempt could still read', async () => {
    const b = new FakeBucket();
    await b.put(
      'config/users-index.json',
      JSON.stringify({ users: { u1: { uid: 'u1', email: 'a@b.test', lastSeenAt: '' } } }),
    );
    await markPendingPurge(b as unknown as R2Bucket, 'u1', actor);

    // A retry runs after the index entry is gone; it must not overwrite.
    await b.put('config/users-index.json', JSON.stringify({ users: {} }));
    await markPendingPurge(b as unknown as R2Bucket, 'u1', actor);

    const markers = await listPendingPurges(b as unknown as R2Bucket);
    expect(markers).toHaveLength(1);
    expect(markers[0].uid).toBe('u1');
    expect(markers[0].email).toBe('a@b.test');
  });

  it('is cleared once the deletion is confirmed', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u2', actor);
    await clearPendingPurge(b as unknown as R2Bucket, 'u2');
    expect(await listPendingPurges(b as unknown as R2Bucket)).toEqual([]);
  });

  it('takes contact details from the caller when the index has none', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u3', actor, {
      email: 'never-heartbeat@b.test',
      displayName: 'Quiet',
    });
    const [marker] = await listPendingPurges(b as unknown as R2Bucket);
    expect(marker.email).toBe('never-heartbeat@b.test');
    expect(marker.displayName).toBe('Quiet');
  });

  it('never replaces a marker another request created first', async () => {
    const b = new FakeBucket();
    // The race: both requests saw no marker, the other one wrote first.
    const original = JSON.stringify({ uid: 'u4', email: 'first@b.test', since: 'then', actorUid: 'x' });
    const head = b.head.bind(b);
    b.head = async (key: string) => {
      const seen = await head(key);
      b.store.set(key, original);
      return seen;
    };
    await markPendingPurge(b as unknown as R2Bucket, 'u4', actor, { email: 'second@b.test' });
    const [marker] = await listPendingPurges(b as unknown as R2Bucket);
    expect(marker.email).toBe('first@b.test');
    expect(marker.since).toBe('then');
  });

  it('lists from metadata, bounded, without a get per marker', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 50; i++) {
      await markPendingPurge(b as unknown as R2Bucket, `bulk_${i}`, actor);
    }
    b.gets = 0;
    const markers = await listPendingPurges(b as unknown as R2Bucket);
    expect(markers).toHaveLength(MAX_PENDING_PURGES_LISTED);
    expect(b.gets).toBe(0);
  });

  it('finds a marker past the listing bound by search', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 50; i++) {
      await markPendingPurge(b as unknown as R2Bucket, `bulk_${i}`, actor, {
        email: `person${i}@b.test`,
      });
    }
    const unsearched = await listPendingPurges(b as unknown as R2Bucket);
    // Keys list in byte order, so bulk_99 is the last marker of all.
    const late = 'person99@b.test';
    expect(unsearched.some((m) => m.email === late)).toBe(false);

    const hits = await listPendingPurges(b as unknown as R2Bucket, late);
    expect(hits.map((m) => m.email)).toEqual([late]);
  });

  it('survives a display name longer than R2 allows in metadata', async () => {
    const b = new FakeBucket();
    const long = 'n'.repeat(9000);
    await markPendingPurge(b as unknown as R2Bucket, 'u5', actor, {
      displayName: long,
    });
    const [listed] = await listPendingPurges(b as unknown as R2Bucket, 'nnnn');
    expect(listed.uid).toBe('u5');
    // The body keeps the whole name.
    const body = JSON.parse(b.store.get('config/pending-purges/u5.json')!);
    expect(body.displayName).toBe(long);
  });

  it('reaches legacy markers past the bound, by uid and after upgrading', async () => {
    const b = new FakeBucket();
    const total = MAX_PENDING_PURGES_LISTED + 50;
    for (let i = 0; i < total; i++) {
      // Written as before markers carried metadata.
      await b.put(
        `config/pending-purges/legacy_${String(i).padStart(3, '0')}.json`,
        JSON.stringify({ uid: `legacy_${String(i).padStart(3, '0')}`, email: `l${i}@b.test`, since: '', actorUid: 'x' }),
      );
    }
    const last = `legacy_${String(total - 1).padStart(3, '0')}`;
    // An exact uid is looked up by key, whatever the listing reached.
    const [byUid] = await listPendingPurges(b as unknown as R2Bucket, last);
    expect(byUid.uid).toBe(last);

    // Each listing upgrades what it read, so the next one reaches the rest.
    await listPendingPurges(b as unknown as R2Bucket);
    const hits = await listPendingPurges(b as unknown as R2Bucket, `l${total - 1}@b.test`);
    expect(hits.map((m) => m.uid)).toEqual([last]);
  });

  it('finds a mixed-case legacy uid past the bound from the console search', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 50; i++) {
      const uid = `Legacy_${String(i).padStart(3, '0')}`;
      await b.put(
        `config/pending-purges/${uid}.json`,
        JSON.stringify({ uid, since: '', actorUid: 'x' }),
      );
    }
    const last = `Legacy_${MAX_PENDING_PURGES_LISTED + 49}`;
    // listUsers lowercases for matching; the key lookup must not.
    const rows = await listUsers(b as unknown as R2Bucket, last);
    expect(rows.map((r) => r.uid)).toEqual([last]);
  });

  it('keeps an exact uid match when more than the bound also match', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 50; i++) {
      await markPendingPurge(b as unknown as R2Bucket, `ax_${i}`, actor);
    }
    await markPendingPurge(b as unknown as R2Bucket, 'x', actor);
    const hits = await listPendingPurges(b as unknown as R2Bucket, 'x');
    expect(hits).toHaveLength(MAX_PENDING_PURGES_LISTED);
    expect(hits[0].uid).toBe('x');
  });

  it('finds a clipped name by the part that was clipped', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u6', actor, {
      displayName: `${'a'.repeat(256)}Needle`,
    });
    const hits = await listPendingPurges(b as unknown as R2Bucket, 'needle');
    expect(hits.map((m) => m.uid)).toEqual(['u6']);
  });

  it('finds a clipped name after more than the bound of clipped misses', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 20; i++) {
      await markPendingPurge(b as unknown as R2Bucket, `clip_${String(i).padStart(3, '0')}`, actor, {
        displayName: `${'b'.repeat(300)}Other${i}`,
      });
    }
    // Sorts after every miss above.
    await markPendingPurge(b as unknown as R2Bucket, 'zz_last', actor, {
      displayName: `${'b'.repeat(300)}Needle`,
    });
    const hits = await listPendingPurges(b as unknown as R2Bucket, 'needle');
    expect(hits.map((m) => m.uid)).toEqual(['zz_last']);
  });

  it('lets user search succeed when the deletion backlog cannot be read', async () => {
    const b = new FakeBucket();
    await b.put(
      'config/users-index.json',
      JSON.stringify({ users: { u1: { uid: 'u1', email: 'a@b.test', lastSeenAt: '' } } }),
    );
    const list = b.list.bind(b);
    b.list = async (opts) => {
      if (opts.prefix.startsWith('config/pending-purges/')) throw new Error('R2 unavailable');
      return list(opts);
    };
    const rows = await listUsers(b as unknown as R2Bucket, 'a@b');
    expect(rows.map((r) => r.uid)).toEqual(['u1']);
  });

  it('still reads markers written before they carried metadata', async () => {
    const b = new FakeBucket();
    await b.put(
      'config/pending-purges/legacy.json',
      JSON.stringify({ uid: 'legacy', email: 'old@b.test', since: 'then', actorUid: 'x' }),
    );
    const [marker] = await listPendingPurges(b as unknown as R2Bucket, 'old@');
    expect(marker.uid).toBe('legacy');
  });

  it('cannot be steered outside its prefix by the uid', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, '../config/admin-team', actor);
    const keys = [...b.store.keys()];
    expect(keys).toHaveLength(1);
    expect(keys[0].startsWith('config/pending-purges/')).toBe(true);
    expect(keys[0]).not.toContain('/config/admin-team');
  });
});

/**
 * A deleted account's token outlives the purge, so the upload path checks a
 * permanent tombstone before and after it writes.
 */
describe('deleted-user tombstones', () => {
  it('is absent until written and never expires', async () => {
    const b = new FakeBucket();
    expect(await isUserDeleted(b as unknown as R2Bucket, 'u9')).toBe(false);
    await markUserDeleted(b as unknown as R2Bucket, 'u9');
    expect(await isUserDeleted(b as unknown as R2Bucket, 'u9')).toBe(true);
    await clearPendingPurge(b as unknown as R2Bucket, 'u9');
    expect(await isUserDeleted(b as unknown as R2Bucket, 'u9')).toBe(true);
  });

  it('can be lifted for a deletion that did not take', async () => {
    const b = new FakeBucket();
    await markUserDeleted(b as unknown as R2Bucket, 'u11');
    await unmarkUserDeleted(b as unknown as R2Bucket, 'u11');
    expect(await isUserDeleted(b as unknown as R2Bucket, 'u11')).toBe(false);
  });

  it('does not mark a uid that merely shares a prefix', async () => {
    const b = new FakeBucket();
    await markUserDeleted(b as unknown as R2Bucket, 'user_1');
    expect(await isUserDeleted(b as unknown as R2Bucket, 'user_10')).toBe(false);
  });
});

/**
 * A finished deletion is not cleared at once: an upload admitted before the
 * tombstone may still commit, and if its own cleanup fails nothing else
 * would find the object. The marker settles, and the scheduled sweep clears
 * the prefix once more before removing it.
 */
describe('settling deletions', () => {
  const t0 = Date.parse('2026-12-04T00:00:00Z');

  it('leaves the console list once settled, and returns if never swept', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u7', actor);
    await settlePendingPurge(b as unknown as R2Bucket, 'u7', t0);

    expect(await listPendingPurges(b as unknown as R2Bucket, '', t0 + 1000)).toEqual([]);
    const overdue = await listPendingPurges(
      b as unknown as R2Bucket,
      '',
      t0 + SETTLE_WINDOW_MS + 2 * 24 * 60 * 60 * 1000,
    );
    expect(overdue.map((m) => m.uid)).toEqual(['u7']);
  });

  it('sweeps a late upload whose own cleanup failed, then clears the marker', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u8', actor);
    await settlePendingPurge(b as unknown as R2Bucket, 'u8', t0);
    // Committed after the last sweep; its post-write delete never ran.
    await b.put('users/u8/late.pdf', 'bytes');

    expect(await finishSettledPurges(b as unknown as R2Bucket, t0 + 1000)).toBe(0);
    expect(b.store.has('users/u8/late.pdf')).toBe(true);

    expect(
      await finishSettledPurges(b as unknown as R2Bucket, t0 + SETTLE_WINDOW_MS + 1),
    ).toBe(1);
    expect(b.store.has('users/u8/late.pdf')).toBe(false);
    expect(b.store.has('config/pending-purges/u8.json')).toBe(false);
  });

  it('purges rows again when it settles, and waits if that fails', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u10', actor);
    await settlePendingPurge(b as unknown as R2Bucket, 'u10', t0);
    const purged: string[] = [];
    let fail = true;
    const purgeRows = async (uid: string) => {
      if (fail) throw new Error('database unreachable');
      purged.push(uid);
    };
    const later = t0 + SETTLE_WINDOW_MS + 1;

    expect(await finishSettledPurges(b as unknown as R2Bucket, later, { purgeRows })).toBe(0);
    expect(b.store.has('config/pending-purges/u10.json')).toBe(true);

    fail = false;
    expect(await finishSettledPurges(b as unknown as R2Bucket, later, { purgeRows })).toBe(1);
    expect(purged).toEqual(['u10']);
    expect(b.store.has('config/pending-purges/u10.json')).toBe(false);
  });

  it('leaves unfinished deletions to the operator', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, 'u9', actor);
    await b.put('users/u9/kept.pdf', 'bytes');
    expect(await finishSettledPurges(b as unknown as R2Bucket, t0 + 10 * SETTLE_WINDOW_MS)).toBe(0);
    expect(b.store.has('users/u9/kept.pdf')).toBe(true);
  });
});
