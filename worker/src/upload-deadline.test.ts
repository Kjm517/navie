import { describe, expect, it } from 'vitest';

import { SETTLE_WINDOW_MS } from './admin-data';
import { MAX_UPLOAD_MS, deadlineStream } from './upload-deadline';

/** Reads [stream] to the end, as R2's put does before it commits. */
async function drain(stream: ReadableStream<Uint8Array>): Promise<number> {
  const reader = stream.getReader();
  let bytes = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return bytes;
    bytes += value.length;
  }
}

/** A body whose chunks arrive as [clock] says, one per tick. */
function slowBody(
  chunks: number,
  advance: () => void,
): ReadableStream<Uint8Array> {
  let sent = 0;
  return new ReadableStream<Uint8Array>({
    pull(controller) {
      if (sent === chunks) {
        controller.close();
        return;
      }
      advance();
      sent += 1;
      controller.enqueue(new Uint8Array(4));
    },
  });
}

/**
 * An upload admitted before an account deletion must not be able to commit
 * after the deletion's last sweep. The deadline is what makes that true.
 */
describe('upload deadline', () => {
  it('passes an upload that finishes in time', async () => {
    let now = 0;
    const body = slowBody(3, () => (now += 1000)).pipeThrough(
      deadlineStream(MAX_UPLOAD_MS, () => now),
    );
    expect(await drain(body)).toBe(12);
  });

  it('never lets a commit land after the settle sweep', async () => {
    // Admitted just before the tombstone; then the client trickles the body
    // past the deletion's settle window, when the last sweep has run.
    let now = 0;
    const body = slowBody(3, () => (now += SETTLE_WINDOW_MS)).pipeThrough(
      deadlineStream(MAX_UPLOAD_MS, () => now),
    );
    await expect(drain(body)).rejects.toThrow(/too long/);
  });

  it('fails at the end of a stream that stalled past the deadline', async () => {
    let now = 0;
    const late = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(4));
      },
      pull(controller) {
        now = MAX_UPLOAD_MS + 1;
        controller.close();
      },
    });
    await expect(
      drain(late.pipeThrough(deadlineStream(MAX_UPLOAD_MS, () => now))),
    ).rejects.toThrow(/too long/);
  });

  it('is shorter than the settle window, with room to spare', () => {
    expect(MAX_UPLOAD_MS * 2).toBeLessThanOrEqual(SETTLE_WINDOW_MS);
  });
});
