# Supabase → Neon migration

**Decisions taken:** all-in on Neon — Neon Postgres + Data API for data, **Managed
Better Auth** for identity. No data or accounts to carry over (dev data only), so
this is a clean break, not a dual-write migration.

**Status:** the code migration is complete. Phase 0 (spike) and Phase 1 (create the Neon
project) remain, and both need a live Neon branch — they are yours, not the code's.

- Supabase is **gone from the codebase.** `supabase_flutter` is off `pubspec.yaml`;
  `supabase_bootstrap.dart`, `supabase_store.dart`, `admin_supabase.dart` and
  `worker/src/supabase-admin.ts` are deleted.
- Worker: `tsc --noEmit` clean. App: `flutter analyze` reports **0 errors** (44 pre-existing
  infos/warnings elsewhere, untouched), and **55/55 tests pass**.
- `neon/schema.sql` — written, **never run against a real Neon branch**.
- Nothing has been run against live Neon. Every network path here is unexercised.

> ⚠️ **Nothing works until Phases 0–1 are done**, because `.env` has no Neon URLs yet.
> `initNeon()` fails closed and names the missing value, so the app runs local-only
> rather than half-broken. Deploy the Worker and ship the app together — the Worker now
> verifies Neon Auth tokens only.

---

## 1. What is actually coupled to Supabase

Seven distinct things, in rough order of cost to move.

| # | Supabase feature | Where it lives | Neon equivalent |
|---|---|---|---|
| 1 | **Auth (GoTrue)** — email/password, Google PKCE, password reset, session persistence | `auth_repository.dart`, `admin_supabase.dart`, `supabase_bootstrap.dart`, `worker/src/auth.ts`, `worker/src/supabase-admin.ts` | Managed Better Auth. **No Dart SDK** — see §2 |
| 2 | **PostgREST data access** — 7 tables via `.from().select()` | `core/sync/supabase_store.dart` | Neon Data API, PostgREST-compatible. Near 1:1 |
| 3 | **RLS** `auth.uid() = user_id` on every table | `supabase/schema.sql` | `auth.user_id()`, **text not uuid** — done in `neon/schema.sql` |
| 4 | **Realtime** `postgres_changes` on 7 tables | `supabase_store.dart` → `watchChanges()` | Neon Realtime (no Dart SDK) or poll — see §5 |
| 5 | **GoTrue Admin API** — create/update/delete/list users | `worker/src/supabase-admin.ts` | Neon management API `…/auth/users` |
| 6 | **`service_role` / `anon` roles + GRANTs + `is_admin()`/`is_staff()`** | `supabase/schema.sql`, `worker/src/admins-db.ts` | `authenticated` / `anonymous`; branch owner replaces `service_role` |
| 7 | **`admin_delete_auth_user()`** deleting from `auth.users` | `supabase/admin_delete_user.sql` | Not expressible in SQL — two-step in the Worker |

**Not affected at all** — worth saying, because it's most of the backend:

- R2 file sync (`core/sync/file_sync.dart`, `worker/src/index.ts` `/file`, `/multipart/*`)
- The whole admin data layer — `worker/src/admin-store.ts` and `admin-data.ts` keep
  config, bug reports, AI usage, team and audit log as **JSON objects in R2**, not in Postgres
- Billing — `billing.ts`, `paymongo.ts`, `vouchers.ts`, RevenueCat (they only consume a verified `uid`)
- The local drift/SQLite database and the entire editor/ink stack
- `sync_engine.dart` — it talks to the `RemoteStore` interface, not to Supabase

---

## 2. The one thing that can invalidate this plan

**Managed Better Auth's session is an opaque HttpOnly cookie**
(`__Secure-neon-auth.session_token`, `SameSite=None`), not a JWT. The Data API wants
`Authorization: Bearer <jwt>`. Neon's docs only show the JWT being obtained through the
**JavaScript** SDK, as `session.access_token`. They do not document the raw HTTP
response shape, and they do not say whether Better Auth's `bearer` plugin is enabled on
the managed instance.

So: **it is not currently established that a Flutter client can get a Data API JWT over
plain HTTP.** Everything else here is routine; this is the item to settle first.

### Recommendation: don't fight it — proxy auth through the Worker

Rather than gamble on the spike, I'd go straight to this shape:

```
Flutter  ──►  Cloudflare Worker  ──►  Managed Better Auth   (JS SDK, cookie jar)
         ◄──  { access_token, expires_at, user }
Flutter  ──►  Neon Data API       (Authorization: Bearer <access_token>)
```

The Worker runs `@neon/auth` in JS — which is the supported path — holds the cookie, and
hands the app a plain JWT. Why I'd pick it even if the spike succeeds:

- Cookie handling, `SameSite=None`, CORS, trusted origins and the OAuth popup/iframe
  requirements all stay in JS, where Neon supports them. None of it reaches Dart.
- Google OAuth gets a stable HTTPS redirect URI on the Worker, which Google accepts.
  A custom mobile scheme as a Better Auth trusted redirect is undocumented.
- The app already treats the Worker as its trusted backend (file sync, billing, admin),
  and `auth_repository.dart` already exposes `idToken()` — so the app-side change is
  "where does the token come from", not a new architecture.
- It's roughly one extra day over the direct-HTTP version, and it removes the risk
  that Neon changes the undocumented bits under us.

The cost: sign-in needs the network path to the Worker (already true for sync), and the
Worker becomes auth-critical, so it needs the same care as billing.

### Phase 0 spike (half a day, do this before writing any app code)

On a throwaway Neon branch with Data API + Managed Better Auth enabled:

1. `GET https://console.neon.tech/api/v2/projects/{project_id}/branches/{branch_id}/auth`
   with the Neon API key → record the real `base_url` and `jwks_url`.
2. `POST {base_url}/sign-up/email` → inspect the **response body** and `Set-Cookie`.
3. `GET {base_url}/get-session` with that cookie → is there a `Set-Auth-Jwt` response
   header, or an `access_token` in the body? **This is the go/no-go for direct Dart.**
4. Also try `Authorization: Bearer <session_token>` → tells you whether the `bearer`
   plugin is on.
5. Take whatever JWT you got and `GET {data_api_url}/documents` → confirm it lands as
   the `authenticated` role and RLS scopes rows.
6. **bytea round-trip.** Insert `\x…` hex into `ink.bytes` through the Data API, read it
   back, assert the bytes are identical. Neon reimplemented PostgREST **in Rust**, and
   `supabase_store.dart:encodeBytea` exists precisely because this round-trip has
   already silently corrupted every drawing once before. Do not skip this.
7. Confirm `neon_auth."user"` vs `neon_auth.users_sync`:
   `select table_name from information_schema.tables where table_schema = 'neon_auth';`
   Neon's own docs disagree, and `neon/schema.sql` bootstraps the first admin from it.

Record the answers in this file before Phase 1 starts.

---

## 3. Work, file by file

### Phase 1 — Neon project + schema (½ day)

- Create the Neon project (**AWS regions only**; IP Allow and Private Networking both
  break auth requests, so leave them off).
- Enable Data API + Managed Better Auth on `main`.
- Run `neon/schema.sql`.
- Configure your **own** Google OAuth credentials — Neon's shared ones are test-only.
- Bootstrap the first admin row (instructions are in the schema file).
- Keep `supabase/*.sql` in the repo until cutover is done, then delete.

### Phase 2 — Worker ✅ done

Four deviations from the plan above, all deliberate:

1. **Creating a staff account uses `POST {auth_base}/sign-up/email`**, the documented
   public route, not a Better Auth `admin` plugin route. Neon does not document an
   admin plugin on the managed instance, so building on one would have been a guess.
   The Worker calls sign-up server-side and discards the session cookie it gets back.
2. **Added `@neondatabase/serverless` and `worker/src/neon-sql.ts`** for the two things
   the Data API cannot reach: `neon_auth` (identity search) and `purge_user_data`.
   `nodejs_compat` is now set in `wrangler.toml` for it. The dependency is isolated to
   that one file.
3. **Identity search got faster by accident.** Supabase paged the GoTrue admin list 200
   users at a time and filtered in the Worker — five round trips per search box
   keystroke, and incomplete past 1000 accounts. It is now one indexed `ilike`.
4. **`neon_auth."user"` vs `neon_auth.users_sync` is probed at runtime**, once per
   isolate, because Neon's docs name both. Spike step 7 still worth doing to know which
   you have.

| File | Change (as built) |
|---|---|
| `worker/src/auth.ts` | Verify Neon Auth JWTs against `{base_url}/.well-known/jwks.json`. **Delete** the HS256 branch and `SUPABASE_JWT_SECRET`. Note: Neon documents `sub`, `email`, `role`, `exp`, `iat` — **but not `iss` or `aud`**, so `assertClaims` must stop requiring them and lean on signature + `exp` + a pinned JWKS URL instead. |
| `worker/src/supabase-admin.ts` → `neon-auth-admin.ts` | Deleted and replaced. `mintServiceRoleJwt`, `isServiceRoleKey`, `resolveGoTrueAdminKey` are gone — there is no service-role JWT to mint. Update and delete go to the management API; create goes to `/sign-up/email`. |
| `worker/src/neon-sql.ts` | **New.** Owner-level SQL: identity search, `purge_user_data`, and an owner-side admin-role read for when there is no caller token to act as. |
| `worker/src/admins-db.ts` | `restBase()` points at the Data API; **`apikey` header dropped** (Bearer JWT alone); service-role fallback gone. `deleteAuthUserViaRpc` → `deleteAuthUserAndData`, which deletes the identity **first**, then the rows — reversing that order would leave an account that can still sign in with its notes gone, which reads as data loss rather than an unfinished delete. |
| `worker/src/admin.ts` | Env renames; the two-attempt delete (RPC then GoTrue) collapses to one call, since both halves now sit behind credentials this Worker holds. |
| `worker/src/index.ts` | Env renames and doc comments. |
| `worker/wrangler.toml` | Vars → `NEON_AUTH_BASE_URL`, `NEON_DATA_API_URL`, `NEON_PROJECT_ID`, `NEON_BRANCH_ID`. Secrets → `NEON_API_KEY`, `NEON_DATABASE_URL`. Committed Supabase URL and anon key **removed**. `nodejs_compat` added. |
| still to do | `worker/src/neon-auth-proxy.ts` — the `/auth/*` routes wrapping `@neon/auth` (≥ 0.8.1), if taking the proxy route in §2. Belongs with Phase 4. |

`worker/src/auth.ts` deliberately does **not** check `iss` or `aud`: Neon documents
`sub`, `email`, `role`, `exp` and `iat` and nothing else, and requiring an undocumented
claim is how you ship a Worker that rejects every token the day Neon renames one. The
JWKS URL comes from our own config, so a token from another instance fails the signature
check regardless. `role === 'authenticated'` **is** required, which also rejects
anonymous tokens from `/token/anonymous` — a uid is what scopes an R2 prefix.

`NEON_API_KEY` is a **control-plane** credential — it can manage the whole project, not
just users. Worker secret only, never near the client.

### Phase 3 — App data layer ✅ written, not yet wired

`lib/core/sync/neon_store.dart`, built on the **`postgrest` Dart package** (now a direct
dependency; it is what `supabase_flutter` wrapped internally all along). The query bodies
port unchanged — `.eq()`, `.gte()`, `.order()`, `.range()`, `.upsert(onConflict:)`,
`.inFilter()`, the `_fetchPageSize = 500` paging, and the `onConflict: 'user_id,page_id'`
fix on `ink`. `RemoteStore`, `RemoteRecord`, `RemoteInk` and `sync_engine.dart` are
untouched; that interface is what made this a one-file job.

Two things are genuinely different:

- **The token arrives per call, not per client.** There is no `Supabase.instance` holding
  a session, so `NeonStore` takes a `Future<String?> Function()` and re-authorises before
  each operation. A long sync run that outlives one token keeps working instead of
  failing halfway with 401s, and an expired session raises a clear `StateError` rather
  than a bare PostgREST 401.
- **`watchChanges()` is a 30 s poll.** See §5.

`supabase_store.dart` is still in place and still what `sync_providers.dart` constructs —
the app has no Neon token source until Phase 4. `EnvConfig.hasNeon` is the switch to flip
then; it is false unless **both** `NEON_DATA_API_URL` and `NEON_AUTH_BASE_URL` are set,
so a half-filled `.env` cannot strand a device between two backends.

`test/neon_store_test.dart` covers the bytea codec hard (13 cases: full round trip at ink
size, every byte value, hex, base64, raw lists, empty, truncated-odd-nibble, non-hex,
junk) plus constructor validation. Pure Dart, no DB — it runs under `flutter test`.
Truncated hex now returns `null` instead of silently dropping the last byte.

**Still to audit:** anywhere `uid` is assumed to be a UUID. It is now an opaque text id.

### Phase 4 — App auth ✅ done (Worker-proxy route)

Built as recommended in §2. The shape that landed:

```
Flutter ──► Worker /auth/*  ──► Managed Better Auth  (cookie stays here)
        ◄── {access_token, expires_at, session_token, user}
Flutter ──► Neon Data API    (Authorization: Bearer <access_token>)
```

`worker/src/neon-auth-proxy.ts` is stateless: the app holds the opaque
`session_token` and presents it; the Worker replays it as a cookie. No KV, no Durable
Object, nothing to expire or migrate.

**The undocumented bit is now one function.** `resolveJwt` tries the `Set-Auth-Jwt`
response header, then `session.access_token`, `access_token`, `session.token` and
`token`, logs which one worked, and fails with a message naming the spike step if none
do. That is the whole surface area of Neon's unwritten token contract.

**Google OAuth.** `POST /auth/google/start` returns a URL; `/auth/google/finish` turns
the resulting cookie into tokens and 302s to the app with them in the URL **fragment** —
never the query string, since a fragment is not sent to servers and stays out of access
logs and `Referer`. `AUTH_REDIRECT_ALLOWLIST` (wrangler.toml) gates the redirect target,
and is load-bearing: without it the finish route would hand tokens to any URL a crafted
link named. Mobile uses `flutter_web_auth_2` (`ASWebAuthenticationSession` / Custom Tab),
which returns the callback URL straight to the awaiting Dart call — so there is no
app-wide deep link listener. Web does a full-page redirect and completes on next load.

| File | Change |
|---|---|
| `lib/features/auth/data/neon_auth_session.dart` | **New.** Holds both tokens, refreshes lazily with a 60 s skew, persists under an injected key, emits `authStateChanges()`. |
| `lib/features/auth/data/auth_models.dart` | **New.** `AppUser` / `AuthResult` / `AuthFailure`, split out so the session and repository don't import each other. Re-exported by `auth_repository.dart`, so no call site changed. |
| `lib/features/auth/data/auth_repository.dart` | Rewritten body, **identical public surface** — no UI file was touched for auth. |
| `lib/app/neon_bootstrap.dart` | **New**, replaces `supabase_bootstrap.dart`. Owns URL resolution, `neonReady`/`neonError`, and the token-supplier global the three SDK-less call sites use. |
| `lib/features/admin/admin_neon.dart` | Replaces `admin_supabase.dart`. Now `typedef AdminAuth = NeonAuthSession` — 305 lines of hand-rolled GoTrue REST client collapse to a second instance with a different preferences key. |
| `lib/core/sync/sync_providers.dart` | Builds `NeonStore` with a per-request token supplier. |
| `AndroidManifest.xml`, `Info.plist` | Scheme `io.supabase.notably` → `notably`; the Android filter moves from `MainActivity` to `flutter_web_auth_2`'s `CallbackActivity`. |
| `.env`, `.env.example`, `scripts/run-chrome.*` | `SUPABASE_*` → `NEON_DATA_API_URL`, `NEON_AUTH_BASE_URL`. |

Three things got **simpler**, which is worth recording because the Supabase versions
looked like essential complexity:

1. **~80 lines of `AuthException` string-sniffing are gone.** The Worker normalises
   upstream errors into sentences for a sign-in screen, so there is one place to fix a
   confusing message. None of the old copy telling users to go click around in the
   Supabase dashboard survived.
2. **`admin_supabase.dart`'s central hazard disappeared.** It avoided a second
   `SupabaseClient` because gotrue syncs sessions between clients over a web
   `BroadcastChannel` keyed on the project URL — which once silently signed the note app
   in as a staff account. With no gotrue client there is no channel. The long comment
   explaining it is preserved in `admin_neon.dart`, and `admin_session_test.dart` still
   pins the behaviour against the new protocol.
3. **"Keep me signed in" is now real on mobile.** The Supabase SDK always persisted a
   login, so `main.dart` had to sign the user out on cold start to fake the setting.
   Owning the storage means `applyPersistence(keepSignedIn: false)` simply keeps the
   session in memory. There is a test for it.

One ordering bug fixed in passing: `initAdminNeon()` ran before
`ensureSharedPreferencesPlatform()`, so its `getInstance()` failed silently inside its
own try/catch and left the admin console unavailable until the next launch.

**Still open from Phase 4:** `main.dart` keeps its `!kIsWeb && !keepSignedIn` cold-start
sign-out. It is now dead code — `applyPersistence` clears storage the moment the setting
is turned off — but harmless, and left in rather than removed blind.

### Phase 4 — original plan (for reference)

`features/auth/data/auth_repository.dart` keeps its **entire public surface** — `AppUser`,
`AuthResult`, `AuthFailure`, `authStateChanges()`, `currentUser`, `idToken()`,
`signInWithEmail`, `signUpWithEmail`, `sendPasswordReset`, `signInWithGoogle`,
`completeOAuthRedirect`, `signOut`, `applyPersistence` — so **no UI file has to change**.
Only the body changes, to either the Worker proxy or Better Auth REST
(`/sign-up/email`, `/sign-in/email`, `/sign-in/social`, `/sign-out`, `/get-session`).

Two things that genuinely get *simpler*:

- `_messageFor(AuthException)` loses the whole pile of Supabase-specific string sniffing
  and the user-facing copy that tells people to go click around in the Supabase dashboard.
- `admin_supabase.dart`'s central hazard **disappears**. That file avoids a second
  `SupabaseClient` because gotrue syncs sessions between clients over a web
  `BroadcastChannel` keyed on the project URL, which once silently signed the note app in
  as a staff account. With no gotrue client there is no channel. The file keeps its
  shape — raw HTTP + its own `SharedPreferences` key, `_refreshSkew` and all — because a
  separate staff session is still the requirement; it just stops being a workaround.

Also:

- `app/supabase_bootstrap.dart` → `app/neon_bootstrap.dart`. Keep the `supabaseReady` /
  `firebaseReady` back-compat getters (rename to `cloudReady` + aliases) so call sites
  don't churn in the same commit.
- `app/env_config.dart` — `SUPABASE_URL`/`SUPABASE_ANON_KEY` out; `NEON_AUTH_BASE_URL`,
  `NEON_DATA_API_URL` in. **No anon key** — the Data API takes the JWT alone.
- `.env`, `.env.example`, `.dart_defines.json`, `scripts/run-chrome.{sh,ps1}` — same renames.
- Deep link `io.supabase.notably://login-callback/` → own scheme, in
  `android/app/src/main/AndroidManifest.xml` and `ios/Runner/Info.plist`.
  **Moot under the Worker-proxy route**, which is part of why I prefer it.
- Mechanical import/token-source swaps: `admin_access.dart`, `admin_api.dart`,
  `admin_auth_providers.dart`, `admin_console_gate.dart`, `admin_sign_in_page.dart`,
  `main.dart`, `app/app.dart`, `app/router.dart`.
- Copy edits: `features/auth/sign_in_screen.dart`, `features/settings/settings_screen.dart`,
  `features/legal/legal_copy.dart`, and the `core/db/tables.dart` comments.
- `pubspec.yaml` — drop `supabase_flutter`, add `postgrest`.

### Phase 5 — Tests (½ day)

`test/supabase_store_test.dart` → `neon_store_test.dart`, `test/admin_session_test.dart`
updated. Both are pure-Dart and stay that way — per CLAUDE.md, DB-backed widget tests
don't run under `flutter test`. `flutter analyze` plus the three-file test command is the
gate.

---

## 4. Order, and what blocks what

```
Phase 2 Worker ✅ ─┐
Phase 3 data   ✅ ─┼─►  Phase 1 Neon project  ──►  Phase 0 spike  ──►  ship
Phase 4 auth   ✅ ─┘      (yours: console)          (confirm, don't discover)
Phase 5 tests  ✅ ─┘
```

Note the spike moved *after* the code rather than before it, and that the Worker-proxy
route is why that was safe. Everything uncertain about Neon Auth is inside `resolveJwt`,
which already tries every plausible shape — so the spike now **confirms** which one is
live instead of deciding what to build.

**What is left, in order:**

1. Create the Neon project (AWS region; leave IP Allow and Private Networking off —
   both break auth requests). Enable Data API + Managed Better Auth on `main`.
2. Run `neon/schema.sql`. Check `neon_auth."user"` vs `neon_auth.users_sync`.
3. Configure your own Google OAuth credentials; Neon's shared ones are test-only.
   Then add the Worker's HTTPS origin (e.g. `https://notably-files.<account>.workers.dev`)
   under **Neon Auth → Configuration → Domains**. Neon checks the `callbackURL`
   that `/auth/google/start` sends and the reset link's `redirectTo` (the
   Worker's own `/auth/reset` page) against that list, and rejects both on a
   fresh branch without it. `AUTH_REDIRECT_ALLOWLIST` is a separate control —
   the Worker-to-app hop — and does not replace this.
4. Fill `NEON_DATA_API_URL`, `NEON_AUTH_BASE_URL` **and `NOTABLY_FILE_ENDPOINT`**
   in `.env`, then run `scripts/sync-env.sh`. The last one is easy to skip
   because it predates this migration and has a built-in default. That default
   is no longer enough: auth goes through the Worker and sign-in posts
   passwords to it, so a build that has not named its Worker explicitly stays
   local-only and the sign-in screen says `NOTABLY_FILE_ENDPOINT` is missing.
5. `wrangler secret put NEON_API_KEY` and `NEON_DATABASE_URL`; set the four vars in
   `wrangler.toml`, including `AUTH_REDIRECT_ALLOWLIST`; deploy. Then add the
   lifecycle rule that sweeps `auth/` -- pending flows, codes from abandoned
   Google sign-ins, and the single-use claims (they are encrypted or
   meaningless at rest, so this is hygiene rather than the only protection):
   `npx wrangler r2 bucket lifecycle add notably-files auth-scratch auth/ --expire-days 1`
6. Sign up through the app. Watch the Worker log: `resolveJwt` prints a line if the JWT
   came from the body rather than `Set-Auth-Jwt`.
   - **Then test Google specifically, in a browser with no existing session.**
     Review raised that Neon's adapter completes an OAuth *verifier* exchange
     against a challenge cookie scoped to Neon's host — not the Worker's. If
     that is right, `/auth/google/finish` sees no session cookie and returns
     `no_session` even after a successful Google sign-in, and the flow needs
     Neon's documented handoff rather than a cookie replay. It was left as
     built rather than rewritten blind: this is the same undocumented
     behaviour the spike exists to settle, and a second unverified flow is no
     better than the first. Email and password do not go through this path.
7. **Verify the bytea round trip with real ink** — draw, sync, open on a second device.
   This is the one that has silently eaten drawings before.
8. Bootstrap the first admin row (instructions in `neon/schema.sql`).

---

## 5. Realtime — the acceptable casualty

`watchChanges()` currently subscribes to `postgres_changes` on all 7 tables and pings the
sync engine. Neon has no drop-in: **Neon Realtime** exists (logical-replication-backed
Live SQL API) but has no Dart client, and enabling logical replication flips `wal_level`
project-wide and restarts computes.

`RemoteStore.watchChanges()` already defaults to `const Stream<void>.empty()`, so the
sync engine is built to work without it — you fall back to sync-on-resume, sync-on-local-edit
and the manual cloud tap. So:

- **Ship with**: `watchChanges()` returning a periodic ping (~30 s while foregrounded).
  Cheap, no new infrastructure, and strictly better than the empty stream.
- **Later, if cross-device latency annoys you**: a Worker SSE endpoint bridging Neon
  Realtime. Fits the proxy architecture from §2.

Call this out as a deliberate, reversible downgrade rather than letting it look like a bug.

---

## 6. Decommissioning Supabase

Done in the codebase: the five files and the dependency are deleted, the committed
project URL and anon key are out of `worker/wrangler.toml`, and `CLAUDE.md` now describes
Neon instead of Firestore.

**Left for you, on the Supabase side** — only once the app works end-to-end on Neon on
Android *and* web, since this is the point of no return:

1. `wrangler secret delete SUPABASE_JWT_SECRET SUPABASE_SERVICE_ROLE_KEY` (the Worker no
   longer reads them, but a live service-role key is worth removing on its own).
2. Rotate the Supabase `service_role` key, then delete the Supabase project.
3. Delete `supabase/*.sql` from the repo. Kept for now as a reference while
   `neon/schema.sql` is still unrun — it is the only record of what the policies and
   grants did before.

### Worth your review

- **`lib/features/legal/legal_copy.dart`** named Supabase as a data processor. I changed
  it to Neon, which is the factually accurate minimum — but this is a legal disclosure
  and Neon is now part of Databricks, so the entity name is your call, not mine.
- **`worker/node_modules` is tracked in git** (1830 files, pre-existing). The
  `@neondatabase/serverless` install added to it. A `git rm -r --cached` plus a
  `.gitignore` entry would fix it, as a separate change.

---

## Sources

- [Neon Data API overview](https://neon.com/docs/data-api/overview) · [access control](https://neon.com/docs/data-api/access-control) · [custom auth providers](https://neon.com/docs/data-api/custom-authentication-providers)
- [A PostgREST-Compatible Data API, Now on Neon](https://neon.com/blog/a-postgrest-compatible-data-api-now-on-neon)
- [About Managed Better Auth](https://neon.com/docs/auth/about) · [authentication flow](https://neon.com/docs/auth/authentication-flow) · [manage auth via API](https://neon.com/docs/auth/guides/manage-auth-api)
- [Managed Better Auth vs self-hosting](https://neon.com/faqs/managed-better-auth-vs-self-hosting-better-auth)
- [Clerk/Auth0/Firebase tokens with Postgres RLS](https://neon.com/faqs/use-clerk-auth0-firebase-jwt-postgres-rls)
- [Neon Realtime overview](https://neon.com/docs/realtime/overview) · [how it works](https://neon.com/docs/realtime/how-it-works)
- [pg_session_jwt](https://neon.com/docs/extensions/pg_session_jwt)
- [Complete Supabase migration guide](https://neon.com/guides/complete-supabase-migration) (database+auth; mostly about preserving data, which we don't need)
