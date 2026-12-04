# Navie

**Learn. Note. Navigate.** Handwritten notes, PDFs, and quizzes on every device.

Live at **[navienotes.com](https://navienotes.com)** — Android, iOS, and web from a single Flutter codebase.

## What it does

- **Handwriting** — pressure-variable ink on an infinite, pannable canvas, with shape recognition, lasso selection, and per-page undo/redo.
- **PDFs** — import a PDF, annotate it in place, and search its full text; headings are detected to build a navigable outline.
- **Quizzes** — generate practice questions from your own notes and PDFs, with the source passage linked back to each question and a history of past attempts.
- **Notebooks** — folders, covers, trash, search, and import/export to PDF or image.
- **Sync** — notes are written to a local database first and synced in the background, so the app stays usable offline and on a bad connection.
- **Accounts and billing** — sign-in, subscription plans, vouchers, and an admin console for users, payments, and content.

## Architecture

```
lib/
  app/          theme, router, providers, environment config
  core/
    db/         Drift (SQLite) tables and the local database
    ink/        stroke model and Float32 point packing
    sync/       sync engine, remote store, conflict fields
    ai/         AI gateway client and prompt construction
    notifications/  local and push notifications
  features/
    library/    shelf, folders, notebooks, trash, covers
    editor/     canvas, ink rendering, PDF text search, quizzes, export
    settings/   plans, billing, vouchers, entitlements
    admin/      admin console (users, payments, documents, audit)
worker/         Cloudflare Worker API (TypeScript)
supabase/       SQL schema and row-level security policies
```

**Client** — Flutter with Riverpod for state and go_router for navigation. Persistence is Drift over SQLite, which runs natively on mobile and over `sqlite3.wasm` on the web.

**Sync** — the local database is the source of truth for the UI. A sync engine reconciles it against Supabase Postgres, with large assets (PDFs, images) going to object storage through the Worker's multipart upload endpoints.

**API** — a Cloudflare Worker fronts everything that cannot live in the client: the AI gateway with response caching and usage accounting, billing and payment intents, voucher redemption, notifications, and admin data access.

**AI** — quiz generation runs through Google Gemini behind the Worker's gateway, so API keys never reach the client.

## Running it

Requires the Flutter SDK (Dart 3.11+).

```bash
cp .env.example .env     # fill in Supabase, Gemini, and Worker values
./scripts/sync-env.sh    # writes .dart_defines.json, which is gitignored
flutter pub get
```

Then run on whichever target you want — the scripts pass the compile-time defines for you:

```bash
./scripts/run-android.sh
./scripts/run-ios.sh
./scripts/run-chrome.sh
```

After changing `lib/core/db/tables.dart` or `database.dart`, regenerate the Drift code:

```bash
dart run build_runner build
```

## Tests

```bash
flutter test
```

34 test files cover sync and conflict handling, billing and entitlement rules, quiz generation, PDF text extraction, the ink codec, and widget behaviour. Database-backed tests inject an in-memory executor rather than loading native SQLite.

## Deployment

- **Web** — built with `./scripts/build-web.sh` and deployed from `vercel_out/`. Git-triggered builds are disabled in `vercel.json` on purpose: Vercel cannot build Flutter web, so an automatic build would publish an empty site over the real one.
- **iOS** — built in CI by `.github/workflows/ios-build.yml`.
- **Worker** — deployed with Wrangler from `worker/`.

## Notes

Secrets are never committed. `.env` and the generated `.dart_defines.json` are gitignored; `.env.example` lists every key the app reads.
