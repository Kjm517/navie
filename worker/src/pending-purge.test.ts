import { describe, expect, it } from 'vitest';

import {
  clearPendingPurge,
  listPendingPurges,
  markPendingPurge,
} from './admin-data';

/** Just enough R2 for the marker helpers: get / put / delete / list. */
class FakeBucket {
  readonly store = new Map<string, string>();

  async put(key: string, value: string): Promise<void> {
    this.store.set(key, value);
  }

  async get(key: string): Promise<{ text(): Promise<string> } | null> {
    const value = this.store.get(key);
    if (value === undefined) return null;
    return { text: async () => value };
  }

  async delete(key: string): Promise<void> {
    this.store.delete(key);
  }

  async list(opts: { prefix: string }) {
    return {
      objects: [...this.store.keys()]
        .filter((k) => k.startsWith(opts.prefix))
        .map((key) => ({ key })),
      truncated: false,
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

  it('cannot be steered outside its prefix by the uid', async () => {
    const b = new FakeBucket();
    await markPendingPurge(b as unknown as R2Bucket, '../config/admin-team', actor);
    const keys = [...b.store.keys()];
    expect(keys).toHaveLength(1);
    expect(keys[0].startsWith('config/pending-purges/')).toBe(true);
    expect(keys[0]).not.toContain('/config/admin-team');
  });
});
