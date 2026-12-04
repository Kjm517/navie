import { describe, expect, it } from 'vitest';

import {
  MAX_PENDING_PURGES_LISTED,
  clearPendingPurge,
  isUserDeleted,
  listPendingPurges,
  markPendingPurge,
  markUserDeleted,
} from './admin-data';

/**
 * Just enough R2 for the marker helpers: get / head / put / delete / list,
 * with `If-None-Match: *` honoured the way R2 does -- a null result and no
 * write when the key exists.
 */
class FakeBucket {
  readonly store = new Map<string, string>();
  gets = 0;

  async put(
    key: string,
    value: string,
    opts?: { onlyIf?: Headers },
  ): Promise<object | null> {
    if (opts?.onlyIf?.get('If-None-Match') === '*' && this.store.has(key)) {
      return null;
    }
    this.store.set(key, value);
    return {};
  }

  async head(key: string): Promise<object | null> {
    return this.store.has(key) ? {} : null;
  }

  async get(key: string): Promise<{ text(): Promise<string> } | null> {
    this.gets += 1;
    const value = this.store.get(key);
    if (value === undefined) return null;
    return { text: async () => value };
  }

  async delete(key: string): Promise<void> {
    this.store.delete(key);
  }

  async list(opts: { prefix: string; limit?: number; cursor?: string }) {
    const all = [...this.store.keys()]
      .filter((k) => k.startsWith(opts.prefix))
      .sort();
    const start = opts.cursor ? Number(opts.cursor) : 0;
    const end = start + (opts.limit ?? 1000);
    return {
      objects: all.slice(start, end).map((key) => ({ key })),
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

  it('bounds how many markers one listing reads', async () => {
    const b = new FakeBucket();
    for (let i = 0; i < MAX_PENDING_PURGES_LISTED + 50; i++) {
      await markPendingPurge(b as unknown as R2Bucket, `bulk_${i}`, actor);
    }
    b.gets = 0;
    const markers = await listPendingPurges(b as unknown as R2Bucket);
    expect(markers).toHaveLength(MAX_PENDING_PURGES_LISTED);
    expect(b.gets).toBeLessThanOrEqual(MAX_PENDING_PURGES_LISTED + 1);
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

  it('does not mark a uid that merely shares a prefix', async () => {
    const b = new FakeBucket();
    await markUserDeleted(b as unknown as R2Bucket, 'user_1');
    expect(await isUserDeleted(b as unknown as R2Bucket, 'user_10')).toBe(false);
  });
});
