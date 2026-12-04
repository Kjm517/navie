import {
  isLifetimeExpiry,
  isLifetimeRecord,
  LIFETIME_EXPIRES_AT,
  readBillingRecord,
  readPaymentLedger,
  type BillingRecord,
  type BillingPlan,
} from './billing';
import {
  appendAudit,
  type AiUsageEvent,
  type AiUsageStore,
  AI_USAGE_KEY,
  AUDIT_KEY,
  type AuditStore,
  BUGS_KEY,
  type BugReport,
  type BugAttachment,
  type BugStatus,
  type BugStore,
  newId,
  readJson,
  TEAM_KEY,
  type TeamMember,
  type TeamStore,
  USERS_INDEX_KEY,
  type UserIndexEntry,
  type UsersIndex,
  writeJson,
} from './admin-store';

const PLAN_MRR_CENTAVOS: Record<BillingPlan, number> = {
  monthly: 19900,
  yearly: Math.round(149900 / 12),
  lifetime: 0,
};

export interface AdminOverview {
  totalUsers: number;
  premiumAccounts: number;
  mrrPhp: number;
  aiSpendEstimateUsd: number;
  openBugs: number;
  storageBytes: number;
  fileCount: number;
  aiEventsInPeriod: number;
  periodDays: number;
}

export interface AdminUserRow {
  uid: string;
  email?: string;
  displayName?: string;
  lastSeenAt?: string;
  storageBytes: number;
  fileCount: number;
  isPremium: boolean;
  plan: BillingPlan | null;
  premiumExpiresAt: string | null;
  /**
   * The account's deletion started and its Postgres rows have not been
   * confirmed gone. Set from a durable R2 marker, so it survives a lost
   * response, a closed console and a Worker restart.
   */
  pendingPurge?: boolean;
}

export interface AdminSubscriptionRow {
  uid: string;
  email?: string;
  isPremium: boolean;
  plan: BillingPlan | null;
  expiresAt: string | null;
  source: string;
  updatedAt: string;
  mrrPhp: number;
}

export interface AdminPaymentRow {
  uid: string;
  email?: string;
  paymentIntentId: string | null;
  plan: string;
  method: string | null;
  amountPhp: number;
  paidAt: string;
  expiresAt: string;
}

export interface AdminDocumentRow {
  uid: string;
  email?: string;
  storageBytes: number;
  fileCount: number;
}

export async function upsertUserHeartbeat(
  bucket: R2Bucket,
  uid: string,
  profile: { email?: string; displayName?: string },
): Promise<UserIndexEntry> {
  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  const existing = index.users[uid];
  const entry: UserIndexEntry = {
    uid,
    email: profile.email ?? existing?.email,
    displayName: profile.displayName ?? existing?.displayName,
    lastSeenAt: new Date().toISOString(),
    storageBytes: existing?.storageBytes,
    fileCount: existing?.fileCount,
  };
  index.users[uid] = entry;
  await writeJson(bucket, USERS_INDEX_KEY, index);
  return entry;
}

export async function discoverUserUids(bucket: R2Bucket): Promise<Set<string>> {
  const uids = new Set<string>();
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix: 'users/', cursor, limit: 1000 });
    for (const obj of page.objects) {
      const parts = obj.key.split('/');
      if (parts.length >= 2 && parts[1]) uids.add(parts[1]);
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return uids;
}

export async function measureUserStorage(
  bucket: R2Bucket,
  uid: string,
): Promise<{ storageBytes: number; fileCount: number }> {
  let storageBytes = 0;
  let fileCount = 0;
  let cursor: string | undefined;
  const prefix = `users/${uid}/`;
  do {
    const page = await bucket.list({ prefix, cursor, limit: 1000 });
    for (const obj of page.objects) {
      if (obj.key.endsWith('/billing.json')) continue;
      storageBytes += obj.size;
      fileCount += 1;
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return { storageBytes, fileCount };
}

async function loadUserRows(bucket: R2Bucket): Promise<AdminUserRow[]> {
  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  const discovered = await discoverUserUids(bucket);
  for (const uid of discovered) index.users[uid] ??= { uid, lastSeenAt: '' };

  const rows: AdminUserRow[] = [];
  for (const uid of Object.keys(index.users)) {
    const profile = index.users[uid];
    const storage = await measureUserStorage(bucket, uid);
    profile.storageBytes = storage.storageBytes;
    profile.fileCount = storage.fileCount;
    const billing = await readBillingRecord(bucket, uid);
    const premium = billing?.isPremium === true &&
      (!billing.expiresAt ||
        isLifetimeRecord(billing) ||
        new Date(billing.expiresAt) > new Date());
    const lifetime = premium && billing != null && isLifetimeRecord(billing);
    rows.push({
      uid,
      email: profile.email,
      displayName: profile.displayName,
      lastSeenAt: profile.lastSeenAt || undefined,
      storageBytes: storage.storageBytes,
      fileCount: storage.fileCount,
      isPremium: premium,
      plan: lifetime ? 'lifetime' : premium ? billing?.plan ?? null : null,
      premiumExpiresAt: lifetime ? null : (billing?.expiresAt ?? null),
    });
  }

  await writeJson(bucket, USERS_INDEX_KEY, index);
  rows.sort((a, b) => (b.lastSeenAt ?? '').localeCompare(a.lastSeenAt ?? ''));
  return rows;
}

export async function getOverview(
  bucket: R2Bucket,
  periodDays: number,
): Promise<AdminOverview> {
  const rows = await loadUserRows(bucket);
  const premium = rows.filter((r) => r.isPremium);
  const mrrPhp = premium.reduce((sum, r) => {
    if (r.plan === 'lifetime') return sum;
    if (r.plan === 'yearly') return sum + PLAN_MRR_CENTAVOS.yearly / 100;
    if (r.plan === 'monthly') return sum + PLAN_MRR_CENTAVOS.monthly / 100;
    return sum;
  }, 0);

  const bugs = await readJson<BugStore>(bucket, BUGS_KEY, { reports: [] });
  const openBugs = bugs.reports.filter((b) => b.status === 'open' || b.status === 'triaged').length;

  const ai = await readJson<AiUsageStore>(bucket, AI_USAGE_KEY, { events: [] });
  const cutoff = Date.now() - periodDays * 86400000;
  const recentAi = ai.events.filter((e) => new Date(e.createdAt).getTime() >= cutoff);
  const totalTokens = recentAi.reduce(
    (s, e) => s + e.promptTokens + e.outputTokens,
    0,
  );
  // Rough Gemini Flash pricing ~ $0.10 / 1M input + $0.40 / 1M output — blended estimate.
  const aiSpendEstimateUsd = Math.round((totalTokens / 1_000_000) * 0.25 * 100) / 100;

  const storageBytes = rows.reduce((s, r) => s + r.storageBytes, 0);
  const fileCount = rows.reduce((s, r) => s + r.fileCount, 0);

  return {
    totalUsers: rows.length,
    premiumAccounts: premium.length,
    mrrPhp: Math.round(mrrPhp),
    aiSpendEstimateUsd,
    openBugs,
    storageBytes,
    fileCount,
    aiEventsInPeriod: recentAi.length,
    periodDays,
  };
}

export async function listUsers(
  bucket: R2Bucket,
  query: string,
  authHits: Array<{ id: string; email?: string; displayName?: string }> = [],
): Promise<AdminUserRow[]> {
  const q = query.trim().toLowerCase();
  // Started alongside the user rows, not after them, and allowed to fail on
  // its own: a broken or slow pending-deletion backlog must not take the
  // whole user search down with it -- that search is how staff reach the
  // backlog to clear it. The query is passed as typed: an exact uid is also
  // looked up by R2 key, and keys are case-sensitive.
  const pendingPurges = listPendingPurges(bucket, query).catch((e) => {
    console.error('Listing unfinished deletions failed:', e);
    return [] as PendingPurge[];
  });
  const rows = await loadUserRows(bucket);
  if (authHits.length > 0) {
    const byUid = new Map(rows.map((r) => [r.uid, r]));
    for (const hit of authHits) {
      const existing = byUid.get(hit.id);
      if (existing) {
        existing.email = existing.email || hit.email;
        existing.displayName = existing.displayName || hit.displayName;
      } else {
        rows.push({
          uid: hit.id,
          email: hit.email,
          displayName: hit.displayName,
          lastSeenAt: undefined,
          storageBytes: 0,
          fileCount: 0,
          isPremium: false,
          plan: null,
          premiumExpiresAt: null,
        });
      }
    }
  }
  // Accounts whose deletion has not finished. By now they are in no other
  // source -- the R2 index entry and the identity are both gone -- so without
  // this the operator could not find them to retry.
  const byUid = new Map(rows.map((r) => [r.uid, r]));
  for (const pending of await pendingPurges) {
    const existing = byUid.get(pending.uid);
    if (existing) {
      existing.pendingPurge = true;
      continue;
    }
    rows.push({
      uid: pending.uid,
      email: pending.email,
      displayName: pending.displayName,
      lastSeenAt: undefined,
      storageBytes: 0,
      fileCount: 0,
      isPremium: false,
      plan: null,
      premiumExpiresAt: null,
      pendingPurge: true,
    });
  }

  if (!q) return rows;
  return rows.filter(
    (r) =>
      r.uid.toLowerCase().includes(q) ||
      (r.email?.toLowerCase().includes(q) ?? false) ||
      (r.displayName?.toLowerCase().includes(q) ?? false),
  );
}

export async function listSubscriptions(
  bucket: R2Bucket,
): Promise<AdminSubscriptionRow[]> {
  const rows = await loadUserRows(bucket);
  return rows
    .filter((r) => r.isPremium || r.premiumExpiresAt != null)
    .map((r) => ({
      uid: r.uid,
      email: r.email,
      isPremium: r.isPremium,
      plan: r.plan,
      expiresAt: r.premiumExpiresAt,
      source: 'paymongo',
      updatedAt: r.lastSeenAt ?? '',
      mrrPhp: r.isPremium
        ? (r.plan === 'lifetime'
            ? 0
            : r.plan === 'yearly'
              ? PLAN_MRR_CENTAVOS.yearly
              : r.plan === 'monthly'
                ? PLAN_MRR_CENTAVOS.monthly
                : 0) / 100
        : 0,
    }));
}

/**
 * Every settled payment across all users, newest first.
 *
 * Reads the per-user ledger written by `grantPremiumFromPayment` — the billing
 * record alone cannot answer this, since it only keeps the latest intent.
 */
export async function listPayments(
  bucket: R2Bucket,
): Promise<AdminPaymentRow[]> {
  const rows = await loadUserRows(bucket);
  const payments: AdminPaymentRow[] = [];

  for (const user of rows) {
    const entries = await readPaymentLedger(bucket, user.uid);
    for (const entry of entries) {
      payments.push({
        uid: user.uid,
        email: user.email,
        paymentIntentId: entry.paymentIntentId ?? null,
        plan: entry.plan,
        method: entry.method ?? null,
        amountPhp: (entry.amountCentavos ?? 0) / 100,
        paidAt: entry.paidAt,
        expiresAt: entry.expiresAt,
      });
    }
  }

  payments.sort((a, b) => b.paidAt.localeCompare(a.paidAt));
  return payments;
}

export async function setSubscription(
  bucket: R2Bucket,
  uid: string,
  body: {
    isPremium: boolean;
    plan?: BillingPlan;
    /** ISO timestamp; when omitted and granting premium, defaults to plan length. */
    expiresAt?: string | null;
  },
  actor: { uid: string; email?: string },
): Promise<BillingRecord> {
  const now = new Date();
  let record: BillingRecord;
  if (body.isPremium) {
    const plan = body.plan ?? 'monthly';
    if (plan !== 'monthly' && plan !== 'yearly' && plan !== 'lifetime') {
      throw new Error('plan must be monthly, yearly, or lifetime.');
    }
    let expiresAt: string;
    if (plan === 'lifetime' || body.expiresAt === null) {
      expiresAt = LIFETIME_EXPIRES_AT;
    } else if (body.expiresAt) {
      const parsed = new Date(body.expiresAt);
      if (Number.isNaN(parsed.getTime())) {
        throw new Error('Invalid expiresAt.');
      }
      expiresAt = parsed.toISOString();
    } else {
      const expires = new Date(now);
      expires.setUTCDate(expires.getUTCDate() + (plan === 'yearly' ? 365 : 30));
      expiresAt = expires.toISOString();
    }
    record = {
      isPremium: true,
      plan: plan === 'lifetime' || isLifetimeExpiry(expiresAt) ? 'lifetime' : plan,
      expiresAt,
      source: 'paymongo',
      updatedAt: now.toISOString(),
    };
  } else {
    record = {
      isPremium: false,
      plan: null,
      expiresAt: null,
      source: 'paymongo',
      updatedAt: now.toISOString(),
    };
  }
  await bucket.put(`users/${uid}/billing.json`, JSON.stringify(record), {
    httpMetadata: { contentType: 'application/json' },
  });
  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: body.isPremium ? 'subscription.grant' : 'subscription.revoke',
    target: uid,
    detail: body.isPremium
      ? `plan=${body.plan ?? 'monthly'};expires=${record.expiresAt}`
      : undefined,
  });
  return record;
}

/** Update admin-facing profile fields in the users index. */
export async function updateUserProfile(
  bucket: R2Bucket,
  uid: string,
  patch: { email?: string | null; displayName?: string | null },
  actor: { uid: string; email?: string },
): Promise<UserIndexEntry> {
  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  const existing = index.users[uid] ?? { uid, lastSeenAt: '' };
  if (patch.email !== undefined) {
    const email = patch.email?.trim();
    existing.email = email && email.length > 0 ? email : undefined;
  }
  if (patch.displayName !== undefined) {
    const name = patch.displayName?.trim();
    existing.displayName = name && name.length > 0 ? name : undefined;
  }
  index.users[uid] = existing;
  await writeJson(bucket, USERS_INDEX_KEY, index);
  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: 'user.update',
    target: uid,
    detail: [
      patch.displayName !== undefined ? `name=${existing.displayName ?? ''}` : null,
      patch.email !== undefined ? `email=${existing.email ?? ''}` : null,
    ]
      .filter(Boolean)
      .join(';'),
  });
  return existing;
}

const PENDING_PURGE_PREFIX = 'config/pending-purges/';

export interface PendingPurge {
  uid: string;
  email?: string;
  displayName?: string;
  since: string;
  actorUid: string;
  /**
   * Set once identity and rows are both gone. The deletion is finished as
   * far as the operator is concerned, but the marker stays until this time
   * so the scheduled sweep can clear any upload that was already admitted
   * when the tombstone went down (see [finishSettledPurges]).
   */
  settleAfter?: string;
}

/**
 * How long after a deletion an upload admitted before the tombstone could
 * still commit. A request body streams for as long as the client sends it,
 * so this is generous; the cost of waiting is one R2 list per account.
 */
export const SETTLE_WINDOW_MS = 60 * 60 * 1000;
/**
 * A settling marker still present this long after its time means the
 * scheduled sweep is not running. It is listed again then, so the operator
 * sees it rather than it sitting silently.
 */
const SETTLE_OVERDUE_MS = 24 * 60 * 60 * 1000;

const pendingPurgeKey = (uid: string) =>
  PENDING_PURGE_PREFIX + encodeURIComponent(uid) + '.json';

/**
 * Records that [uid]'s deletion has begun, *before* anything is deleted.
 *
 * Supabase cascaded identity deletion into the rows in one statement; here
 * identity and rows are separate calls, and a failure, a timeout or a lost
 * response between them used to leave personal data behind with no record
 * anywhere that it existed. Written first and cleared only when both halves
 * are confirmed, this is that record. An existing marker keeps its original
 * `since` and contact details, which the first attempt could still read.
 *
 * [contact] is what the caller read from Neon before deleting the identity.
 * The R2 index only knows accounts that have sent a heartbeat, so without it
 * an account that never had would be listed by bare uid -- the one thing an
 * operator cannot search for.
 *
 * Created with `If-None-Match: *`, not a read-then-write: two concurrent
 * deletes would otherwise both see no marker and the second would replace
 * the first's `since`, and a retry after the index entry was dropped would
 * replace the contact details with nothing.
 */
export async function markPendingPurge(
  bucket: R2Bucket,
  uid: string,
  actor: { uid: string },
  contact?: { email?: string; displayName?: string },
): Promise<void> {
  if (await bucket.head(pendingPurgeKey(uid))) return;
  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  const profile = index.users[uid];
  const marker: PendingPurge = {
    uid,
    email: profile?.email ?? contact?.email,
    displayName: profile?.displayName ?? contact?.displayName,
    since: new Date().toISOString(),
    actorUid: actor.uid,
  };
  // Null when a marker appeared since the head: the earlier one stands.
  await bucket.put(pendingPurgeKey(uid), JSON.stringify(marker), {
    onlyIf: new Headers({ 'If-None-Match': '*' }),
    // The same fields again as metadata, which `list` returns with the key:
    // the console can then list and search every marker without one get
    // per marker.
    customMetadata: markerMetadata(marker),
  });
}

/**
 * The longest contact field copied into metadata. R2 rejects an object whose
 * metadata passes 8 KiB, and the profile editor accepts names longer than
 * that: copied whole, a long name failed the marker write and stopped the
 * deletion before it began. The body keeps the full value; the listing gets
 * a prefix, which is still enough to search by.
 */
const METADATA_FIELD_MAX = 256;

function clip(value: string): string {
  return value.length > METADATA_FIELD_MAX
    ? value.slice(0, METADATA_FIELD_MAX)
    : value;
}

function markerMetadata(marker: PendingPurge): Record<string, string> {
  const meta: Record<string, string> = {
    uid: marker.uid,
    since: marker.since,
    actorUid: marker.actorUid,
  };
  if (marker.email) meta.email = clip(marker.email);
  if (marker.displayName) meta.displayName = clip(marker.displayName);
  if (marker.settleAfter) meta.settleAfter = marker.settleAfter;
  // Searches that miss the clipped prefix read the body for these, so a
  // name is still found by its tail.
  if (
    (marker.email?.length ?? 0) > METADATA_FIELD_MAX ||
    (marker.displayName?.length ?? 0) > METADATA_FIELD_MAX
  ) {
    meta.clipped = '1';
  }
  return meta;
}

function markerFromMetadata(
  meta: Record<string, string> | undefined,
): PendingPurge | null {
  if (!meta?.uid) return null;
  return {
    uid: meta.uid,
    email: meta.email || undefined,
    displayName: meta.displayName || undefined,
    since: meta.since ?? '',
    actorUid: meta.actorUid ?? '',
    settleAfter: meta.settleAfter || undefined,
  };
}

/** Listed to the operator: unfinished, or settling long past its time. */
function needsOperator(marker: PendingPurge, now: number): boolean {
  if (!marker.settleAfter) return true;
  const at = Date.parse(marker.settleAfter);
  return Number.isNaN(at) || now > at + SETTLE_OVERDUE_MS;
}

async function readMarker(
  bucket: R2Bucket,
  key: string,
): Promise<{ marker: PendingPurge; etag?: string } | null> {
  const body = await bucket.get(key);
  if (!body) return null;
  try {
    const marker = JSON.parse(await body.text()) as PendingPurge;
    return marker.uid ? { marker, etag: body.etag } : null;
  } catch {
    // A corrupt marker is skipped, not fatal to the whole user list.
    return null;
  }
}

/**
 * Rewrites [marker] with metadata, only if it is still the version read.
 * Markers written before they carried metadata are upgraded this way as the
 * console lists them, so the legacy read path empties itself.
 */
async function rewriteMarker(
  bucket: R2Bucket,
  key: string,
  marker: PendingPurge,
  etag: string | undefined,
): Promise<void> {
  await bucket.put(key, JSON.stringify(marker), {
    ...(etag ? { onlyIf: { etagMatches: etag } } : {}),
    customMetadata: markerMetadata(marker),
  });
}

function markerMatches(marker: PendingPurge, q: string): boolean {
  return (
    marker.uid.toLowerCase().includes(q) ||
    (marker.email?.toLowerCase().includes(q) ?? false) ||
    (marker.displayName?.toLowerCase().includes(q) ?? false)
  );
}

export async function clearPendingPurge(
  bucket: R2Bucket,
  uid: string,
): Promise<void> {
  await bucket.delete(pendingPurgeKey(uid));
}

/**
 * Marks [uid]'s deletion done but not yet settled: identity and rows are
 * gone, and the marker now waits out [SETTLE_WINDOW_MS] for the scheduled
 * sweep instead of being cleared.
 *
 * Clearing it at once left nothing durable behind if an upload admitted
 * before the tombstone committed after the last sweep *and* its own
 * post-write cleanup failed: an orphaned object with no record anywhere.
 */
export async function settlePendingPurge(
  bucket: R2Bucket,
  uid: string,
  now = Date.now(),
): Promise<void> {
  const key = pendingPurgeKey(uid);
  const read = await readMarker(bucket, key);
  const marker: PendingPurge = read?.marker ?? {
    uid,
    since: new Date(now).toISOString(),
    actorUid: '',
  };
  marker.settleAfter = new Date(now + SETTLE_WINDOW_MS).toISOString();
  await bucket.put(key, JSON.stringify(marker), {
    customMetadata: markerMetadata(marker),
  });
}

/**
 * The scheduled half of a deletion: for every marker past its settle time,
 * sweeps `users/{uid}/` once more and only then removes the marker. Runs
 * from the Worker's cron trigger; a failure leaves the marker for the next
 * run. Returns how many deletions it finished.
 */
export async function finishSettledPurges(
  bucket: R2Bucket,
  now = Date.now(),
  options: { purgeRows?: (uid: string) => Promise<void> } = {},
): Promise<number> {
  let finished = 0;
  let cursor: string | undefined;
  do {
    const page = await bucket.list({
      prefix: PENDING_PURGE_PREFIX,
      cursor,
      limit: 1000,
      include: ['customMetadata'],
    });
    for (const obj of page.objects) {
      const marker = markerFromMetadata(obj.customMetadata);
      if (!marker?.settleAfter) continue;
      const at = Date.parse(marker.settleAfter);
      if (Number.isNaN(at) || at > now) continue;
      try {
        await sweepUserPrefix(bucket, marker.uid);
        // Rows written with a token issued before the deletion; see the
        // cron handler in index.ts.
        await options.purgeRows?.(marker.uid);
        await bucket.delete(obj.key);
        finished += 1;
      } catch (e) {
        console.error(`Settling the deletion of ${marker.uid} failed:`, e);
      }
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return finished;
}

/**
 * The most markers one listing returns, and the most legacy markers (written
 * before markers carried metadata) one listing reads with a get each. Each
 * legacy marker read is upgraded in place, so the next listing reaches the
 * ones after it.
 */
export const MAX_PENDING_PURGES_LISTED = 200;
const PENDING_PURGE_READ_CONCURRENCY = 16;

/**
 * Unfinished deletions, filtered by [query] (uid, email or name) before the
 * result is bounded.
 *
 * Every page is listed, with each marker's fields as metadata, so the
 * search covers all of them; R2 may return fewer than 1000 keys a page when
 * metadata is included, so no page count is assumed. A query that is
 * exactly a uid is also looked up by key, which finds a marker whatever the
 * listing did. Markers from before the metadata are read, bounded, and
 * upgraded as they are.
 */
export async function listPendingPurges(
  bucket: R2Bucket,
  query = '',
  now = Date.now(),
): Promise<PendingPurge[]> {
  const exact = query.trim();
  const q = exact.toLowerCase();
  const found = new Map<string, PendingPurge>();
  const consider = (marker: PendingPurge) => {
    if (needsOperator(marker, now) && (!q || markerMatches(marker, q))) {
      found.set(marker.uid, marker);
    }
  };
  // Read with a get each, bounded: markers from before the metadata, and
  // markers whose clipped metadata missed a search the full body may match.
  const legacyKeys: string[] = [];
  const clippedKeys: string[] = [];
  let cursor: string | undefined;
  do {
    const page = await bucket.list({
      prefix: PENDING_PURGE_PREFIX,
      cursor,
      limit: 1000,
      include: ['customMetadata'],
    });
    for (const obj of page.objects) {
      const marker = markerFromMetadata(obj.customMetadata);
      if (marker) {
        consider(marker);
        if (
          q &&
          !found.has(marker.uid) &&
          obj.customMetadata?.clipped === '1' &&
          needsOperator(marker, now)
        ) {
          clippedKeys.push(obj.key);
        }
      } else if (legacyKeys.length < MAX_PENDING_PURGES_LISTED) {
        legacyKeys.push(obj.key);
      }
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);

  const readAndUpgrade = async (key: string): Promise<PendingPurge | null> => {
    const read = await readMarker(bucket, key);
    if (!read) return null;
    try {
      await rewriteMarker(bucket, key, read.marker, read.etag);
    } catch (e) {
      // Still listed from the body; the next listing tries again.
      console.error('Upgrading a pending-purge marker failed:', e);
    }
    return read.marker;
  };
  for (let i = 0; i < legacyKeys.length; i += PENDING_PURGE_READ_CONCURRENCY) {
    const batch = await Promise.all(
      legacyKeys.slice(i, i + PENDING_PURGE_READ_CONCURRENCY).map(readAndUpgrade),
    );
    for (const marker of batch) if (marker) consider(marker);
  }

  // Every clipped candidate is checked, in bounded batches, until the
  // result is full. A fixed cap on candidates meant a match after the first
  // 200 was never read, and repeating the search reread the same 200.
  // Clipping needs a name or email over 256 characters, so this set is small.
  const readFull = async (key: string) => (await readMarker(bucket, key))?.marker;
  for (
    let i = 0;
    i < clippedKeys.length && found.size < MAX_PENDING_PURGES_LISTED;
    i += PENDING_PURGE_READ_CONCURRENCY
  ) {
    const batch = await Promise.all(
      clippedKeys.slice(i, i + PENDING_PURGE_READ_CONCURRENCY).map(readFull),
    );
    for (const marker of batch) if (marker) consider(marker);
  }

  // An exact uid comes first, so the bound below can never drop it.
  let exactMatch = exact ? found.get(exact) : undefined;
  if (exact && !exactMatch) {
    const read = await readMarker(bucket, pendingPurgeKey(exact));
    if (read && needsOperator(read.marker, now)) exactMatch = read.marker;
  }
  const rest = [...found.values()].filter((m) => m.uid !== exact);
  return (exactMatch ? [exactMatch, ...rest] : rest).slice(
    0,
    MAX_PENDING_PURGES_LISTED,
  );
}

const DELETED_USER_PREFIX = 'config/deleted-users/';
const deletedUserKey = (uid: string) =>
  DELETED_USER_PREFIX + encodeURIComponent(uid);

/**
 * Permanent record that [uid] was deleted, written before any of its files
 * are.
 *
 * The purge lists `users/{uid}/` and deletes what it finds, but the user's
 * bearer token stays valid until it expires, so an upload that landed after
 * the listing survived the purge -- a file belonging to nobody, that nothing
 * would ever clean up. The upload path checks this before and after it
 * writes. Never cleared: Neon does not reuse user ids, so a tombstone cannot
 * shadow a new account.
 */
export async function markUserDeleted(
  bucket: R2Bucket,
  uid: string,
): Promise<void> {
  await bucket.put(deletedUserKey(uid), new Date().toISOString());
}

/**
 * Lifts [uid]'s tombstone. Only for a deletion that did not take: the login
 * still exists, and leaving the tombstone would refuse every upload of a
 * live account with no supported way back. A retry writes it again.
 */
export async function unmarkUserDeleted(
  bucket: R2Bucket,
  uid: string,
): Promise<void> {
  await bucket.delete(deletedUserKey(uid));
}

export async function isUserDeleted(
  bucket: R2Bucket,
  uid: string,
): Promise<boolean> {
  return (await bucket.head(deletedUserKey(uid))) !== null;
}

/** Deletes every object under `users/{uid}/`; returns how many. */
export async function sweepUserPrefix(
  bucket: R2Bucket,
  uid: string,
): Promise<number> {
  const prefix = `users/${uid}/`;
  let deleted = 0;
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix, cursor, limit: 1000 });
    for (const obj of page.objects) {
      await bucket.delete(obj.key);
      deleted += 1;
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return deleted;
}

/** Delete all R2 objects under users/{uid}/ and drop the index entry. */
export async function deleteUserData(
  bucket: R2Bucket,
  uid: string,
  actor: { uid: string; email?: string },
): Promise<{ deletedObjects: number }> {
  const deletedObjects = await sweepUserPrefix(bucket, uid);

  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  if (index.users[uid]) {
    delete index.users[uid];
    await writeJson(bucket, USERS_INDEX_KEY, index);
  }

  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: 'user.delete',
    target: uid,
    detail: `objects=${deletedObjects}`,
  });
  return { deletedObjects };
}

/** Delete a user's R2 files (PDFs/images) but keep billing.json. */
export async function deleteUserFiles(
  bucket: R2Bucket,
  uid: string,
  actor: { uid: string; email?: string },
): Promise<{ deletedObjects: number }> {
  const prefix = `users/${uid}/`;
  let deletedObjects = 0;
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix, cursor, limit: 1000 });
    for (const obj of page.objects) {
      if (obj.key.endsWith('/billing.json')) continue;
      await bucket.delete(obj.key);
      deletedObjects += 1;
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);

  const index = await readJson<UsersIndex>(bucket, USERS_INDEX_KEY, { users: {} });
  if (index.users[uid]) {
    index.users[uid].storageBytes = 0;
    index.users[uid].fileCount = 0;
    await writeJson(bucket, USERS_INDEX_KEY, index);
  }

  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: 'documents.delete',
    target: uid,
    detail: `objects=${deletedObjects}`,
  });
  return { deletedObjects };
}

export async function listDocuments(
  bucket: R2Bucket,
): Promise<AdminDocumentRow[]> {
  const rows = await loadUserRows(bucket);
  return rows
    .map((r) => ({
      uid: r.uid,
      email: r.email,
      storageBytes: r.storageBytes,
      fileCount: r.fileCount,
    }))
    .sort((a, b) => b.storageBytes - a.storageBytes);
}

export async function submitBugReport(
  bucket: R2Bucket,
  input: {
    uid: string;
    email?: string;
    category: string;
    subject: string;
    description: string;
    device: string;
    attachments?: Array<{ name: string; mime: string; data: string }>;
  },
): Promise<BugReport> {
  const store = await readJson<BugStore>(bucket, BUGS_KEY, { reports: [] });
  const now = new Date().toISOString();
  const id = newId('bug');
  const attachments: BugAttachment[] = [];
  const incoming = (input.attachments ?? []).slice(0, 3);
  for (let i = 0; i < incoming.length; i += 1) {
    const item = incoming[i];
    const mime = (item.mime || 'application/octet-stream').slice(0, 80);
    if (!mime.startsWith('image/')) continue;
    const binary = Uint8Array.from(atob(item.data.replace(/^data:[^;]+;base64,/, '')), (c) =>
      c.charCodeAt(0),
    );
    if (binary.byteLength === 0 || binary.byteLength > 1_500_000) continue;
    const ext = mime.includes('png') ? 'png' : mime.includes('webp') ? 'webp' : 'jpg';
    const key = `bugs/${id}/${i}.${ext}`;
    await bucket.put(key, binary, { httpMetadata: { contentType: mime } });
    attachments.push({
      key,
      name: (item.name || `screenshot-${i + 1}.${ext}`).slice(0, 80),
      mime,
    });
  }
  const report: BugReport = {
    id,
    uid: input.uid,
    email: input.email,
    category: input.category,
    subject: input.subject.trim(),
    description: input.description.trim(),
    device: input.device,
    status: 'open',
    createdAt: now,
    updatedAt: now,
    attachments: attachments.length > 0 ? attachments : undefined,
  };
  store.reports.unshift(report);
  store.reports = store.reports.slice(0, 200);
  await writeJson(bucket, BUGS_KEY, store);
  return report;
}

export async function listBugReports(bucket: R2Bucket): Promise<BugReport[]> {
  const store = await readJson<BugStore>(bucket, BUGS_KEY, { reports: [] });
  return store.reports;
}

export async function updateBugStatus(
  bucket: R2Bucket,
  id: string,
  status: BugStatus | undefined,
  actor: { uid: string; email?: string },
  reply?: string,
): Promise<BugReport | null> {
  const store = await readJson<BugStore>(bucket, BUGS_KEY, { reports: [] });
  const report = store.reports.find((r) => r.id === id);
  if (!report) return null;
  const now = new Date().toISOString();
  if (status) report.status = status;
  if (reply !== undefined) {
    report.adminReply = reply.trim();
    report.adminReplyAt = now;
  }
  report.updatedAt = now;
  await writeJson(bucket, BUGS_KEY, store);
  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: reply ? 'bug.reply' : 'bug.update',
    target: id,
    detail: [status, reply ? 'reply' : undefined].filter(Boolean).join(','),
  });
  return report;
}

export async function readBugAttachment(
  bucket: R2Bucket,
  id: string,
  index: number,
): Promise<{ body: ArrayBuffer; mime: string; name: string } | null> {
  const store = await readJson<BugStore>(bucket, BUGS_KEY, { reports: [] });
  const report = store.reports.find((r) => r.id === id);
  const file = report?.attachments?.[index];
  if (!file) return null;
  const object = await bucket.get(file.key);
  if (!object) return null;
  return {
    body: await object.arrayBuffer(),
    mime: file.mime,
    name: file.name,
  };
}

export async function recordAiUsage(
  bucket: R2Bucket,
  input: {
    uid: string;
    feature: string;
    promptTokens: number;
    outputTokens: number;
  },
): Promise<AiUsageEvent> {
  const store = await readJson<AiUsageStore>(bucket, AI_USAGE_KEY, { events: [] });
  const event: AiUsageEvent = {
    id: newId('ai'),
    uid: input.uid,
    feature: input.feature,
    promptTokens: input.promptTokens,
    outputTokens: input.outputTokens,
    createdAt: new Date().toISOString(),
  };
  store.events.unshift(event);
  store.events = store.events.slice(0, 2000);
  await writeJson(bucket, AI_USAGE_KEY, store);
  return event;
}

export interface AiUsageSummary {
  totalEvents: number;
  totalPromptTokens: number;
  totalOutputTokens: number;
  estimatedSpendUsd: number;
  byUser: { uid: string; events: number; tokens: number }[];
  recent: AiUsageEvent[];
}

export async function getAiUsage(
  bucket: R2Bucket,
  periodDays: number,
): Promise<AiUsageSummary> {
  const store = await readJson<AiUsageStore>(bucket, AI_USAGE_KEY, { events: [] });
  const cutoff = Date.now() - periodDays * 86400000;
  const recent = store.events.filter(
    (e) => new Date(e.createdAt).getTime() >= cutoff,
  );
  const totalPromptTokens = recent.reduce((s, e) => s + e.promptTokens, 0);
  const totalOutputTokens = recent.reduce((s, e) => s + e.outputTokens, 0);
  const totalTokens = totalPromptTokens + totalOutputTokens;

  const byUserMap = new Map<string, { events: number; tokens: number }>();
  for (const e of recent) {
    const row = byUserMap.get(e.uid) ?? { events: 0, tokens: 0 };
    row.events += 1;
    row.tokens += e.promptTokens + e.outputTokens;
    byUserMap.set(e.uid, row);
  }
  const byUser = [...byUserMap.entries()]
    .map(([uid, v]) => ({ uid, ...v }))
    .sort((a, b) => b.tokens - a.tokens);

  return {
    totalEvents: recent.length,
    totalPromptTokens,
    totalOutputTokens,
    estimatedSpendUsd: Math.round((totalTokens / 1_000_000) * 0.25 * 100) / 100,
    byUser,
    recent: recent.slice(0, 50),
  };
}

export async function listTeam(
  bucket: R2Bucket,
  envUids: Set<string>,
): Promise<TeamMember[]> {
  const store = await readJson<TeamStore>(bucket, TEAM_KEY, { members: [] });
  const seen = new Set(store.members.map((m) => m.uid));
  for (const uid of envUids) {
    if (!seen.has(uid)) {
      store.members.push({
        uid,
        role: 'admin',
        addedAt: new Date().toISOString(),
      });
    }
  }
  return store.members;
}

export async function addTeamMember(
  bucket: R2Bucket,
  member: { uid: string; email?: string; role?: 'admin' | 'viewer' },
  actor: { uid: string; email?: string },
): Promise<TeamMember> {
  const store = await readJson<TeamStore>(bucket, TEAM_KEY, { members: [] });
  const existing = store.members.find((m) => m.uid === member.uid);
  if (existing) {
    existing.email = member.email ?? existing.email;
    existing.role = member.role ?? existing.role;
    await writeJson(bucket, TEAM_KEY, store);
    return existing;
  }
  const row: TeamMember = {
    uid: member.uid.trim(),
    email: member.email?.trim(),
    role: member.role ?? 'admin',
    addedAt: new Date().toISOString(),
    addedBy: actor.uid,
  };
  store.members.push(row);
  await writeJson(bucket, TEAM_KEY, store);
  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: 'team.add',
    target: row.uid,
    detail: row.role,
  });
  return row;
}

export async function removeTeamMember(
  bucket: R2Bucket,
  uid: string,
  actor: { uid: string; email?: string },
): Promise<boolean> {
  const store = await readJson<TeamStore>(bucket, TEAM_KEY, { members: [] });
  const before = store.members.length;
  store.members = store.members.filter((m) => m.uid !== uid);
  if (store.members.length === before) return false;
  await writeJson(bucket, TEAM_KEY, store);
  await appendAudit(bucket, {
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: 'team.remove',
    target: uid,
  });
  return true;
}

export async function listAudit(bucket: R2Bucket): Promise<AuditStore['entries']> {
  const store = await readJson<AuditStore>(bucket, AUDIT_KEY, { entries: [] });
  return store.entries;
}

/** Wipe the audit log. Returns how many entries were removed. */
export async function clearAudit(bucket: R2Bucket): Promise<number> {
  const store = await readJson<AuditStore>(bucket, AUDIT_KEY, { entries: [] });
  const count = store.entries.length;
  await writeJson(bucket, AUDIT_KEY, { entries: [] } satisfies AuditStore);
  return count;
}
