/**
 * A hard upper bound on how long an upload may take to commit.
 *
 * Account deletion clears `users/{uid}/` and then, after a settle window,
 * clears it once more before its record is removed (see
 * `settlePendingPurge`). That only works if an upload admitted before the
 * deletion cannot commit *after* the settle window -- and a streamed request
 * body has no duration limit of its own. This makes the bound real: the body
 * is passed through a stream that errors once the deadline passes, so R2
 * never receives its end and the object is never written.
 *
 * Must stay well inside `SETTLE_WINDOW_MS` in admin-data.ts.
 */
export const MAX_UPLOAD_MS = 30 * 60 * 1000;

export class UploadDeadlineExceeded extends Error {
  constructor() {
    super('Upload took too long and was not stored. Try again.');
    this.name = 'UploadDeadlineExceeded';
  }
}

/**
 * A pass-through stream that fails on the first chunk, or at the end of the
 * stream, after [deadline] (epoch ms). A client that stalls without sending
 * anything never reaches the end, so it never commits either.
 */
export function deadlineStream(
  deadline: number,
  now: () => number = Date.now,
): TransformStream<Uint8Array, Uint8Array> {
  return new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      if (now() > deadline) {
        controller.error(new UploadDeadlineExceeded());
        return;
      }
      controller.enqueue(chunk);
    },
    flush(controller) {
      if (now() > deadline) controller.error(new UploadDeadlineExceeded());
    },
  });
}
