# Notably — GoodNotes-style note-taking app

Cross-platform (Android/iOS/web) note-taking app built with **Flutter**, replicating GoodNotes. The owner is adding one custom feature: **adjustable / extendable page margins** — the codebase is structured so that is an additive change, not a rewrite.

## Stack
- **Flutter** (Material 3), **Riverpod** for state, **go_router** for navigation.
- **drift** (SQLite) for local persistence; binary assets on disk via `path_provider`.
- **perfect_freehand** for pressure-variable ink geometry, rendered via `CustomPainter`.
- Planned: `google_mlkit_digital_ink_recognition` (OCR search).
- Cloud: **Neon Postgres** for notes, via its **Data API** (PostgREST-compatible) with
  RLS on `auth.user_id()`; **Cloudflare R2 behind a Worker** (`worker/`) for binaries.
  Schema lives in `neon/schema.sql`.
- Auth: **Neon Managed Better Auth**, reached through the Worker's `/auth/*` proxy —
  the Worker holds the opaque session cookie and hands the app a bearer JWT. The app
  has no auth SDK; see `docs/neon-migration.md` for why.
- History: Firestore → Supabase → Neon. Comments across `worker/src/` and the tests
  explain decisions by reference to what broke before; they are deliberate, not stale.

## Commands
- Run (Chrome, loads `.env`): `./scripts/run-chrome.sh` or `./scripts/run-chrome.ps1`
- Run: `flutter run -d <device>` (Android device/emulator recommended for stylus).
- Analyze: `flutter analyze`
- Tests: `flutter test test/core_logic_test.dart test/widget_test.dart test/editor_top_bar_test.dart test/neon_store_test.dart test/admin_session_test.dart test/billing_ladder_test.dart test/billing_pricing_test.dart test/entitlement_logic_test.dart test/paymongo_model_test.dart test/billing_ui_test.dart test/flashcards_srs_test.dart test/flashcards_repository_test.dart test/flashcard_generator_test.dart`
- Worker tests: `cd worker && npm test` (vitest; billing grant/entitlement logic)
  - `test/pdf_page_text_test.dart` is excluded: pdfrx's native engine never
    loads under `flutter test`, so those four tests time out at 30s.
  - Note: DB-backed widget tests are NOT run under `flutter test` — `sqlite3_flutter_libs` (native) isn't available there and unsettled spinners hang `pumpAndSettle`. Keep tests either pure-Dart or DB-injected.
- Web: use the Chrome script above so `--dart-define-from-file=.dart_defines.json` is always passed. `sqlite3.wasm` + `drift_worker.js` live in `web/`.
- Worker typecheck: `cd worker && npx tsc --noEmit` (run after touching `worker/src/`).

## Architecture (feature-first)
```
lib/
  app/         theme, router, root providers (database, prefs, theme mode)
  core/
    db/        drift tables + AppDatabase (+ generated database.g.dart)
    ink/       InkStroke model (+ Float32 point packing)
    models/    enums, MarginSpec (the custom-feature seam), page geometry
  features/
    library/   shelf, folders, notebooks, trash, search, cover styles
    editor/
      canvas/  PageCanvas (pan/zoom + draw/erase), ink painters
      ink/     StrokeRenderer (perfect_freehand -> Path)
      pages/   PaperPainter (templates + margin guides)
      state/   EditorController (Notifier: tools, undo/redo, persistence)
      widgets/ toolbar, page settings + margins sheet, thumbnails drawer
    flashcards/ decks, cards, SM-2 scheduling, AI deck generation
    settings/  theme mode
```

## Design system
All colour, type and radius decisions live in `lib/app/design.dart` — **never hard-code a colour in a widget.**
- `AppTokens` is a `ThemeExtension` with semantic slots (`canvas`, `surface`, `surfaceAlt`, `fill`, `line`, `lineStrong`, `text`/`Secondary`/`Muted`/`Faint`, `accent`, `accentText`, `accentSoft`). Read it as `context.tokens`.
- `accent` is the fill accent; `accentText` is the same hue lifted for legibility on dark. Use `accentText` for text/icons, `accent` for fills.
- Type: **Figtree** for UI (set on the text theme), **Space Mono** for anything numeric or caption-like — page counts, file sizes, dates, section headers. Use `AppTokens.mono(...)` and `AppTokens.sectionLabel(...)`. Both come from `google_fonts` (fetched at runtime, same as the previous Inter).
- Radii come from `Radii` (`card` 16, `control` 12, `inner` 9, `sheet` 26).
- Recurring shape: a **recessed track** (`fill`) holding a **raised active pill** (`surface` + soft shadow) — used by the view toggle, the sidebar tabs, and the editor tool group. Reuse it rather than inventing a new selected state.
- `AppTheme` writes the `ColorScheme` out explicitly. Do **not** switch it back to `ColorScheme.fromSeed`: seeding harmonises every slot towards the accent hue and turns these near-neutral greys indigo.

### Responsive layout
- Library: `kSidebarBreakpoint` (900) — above it a persistent `LibrarySidebar`, below it filter chips + FAB.
- Editor: `EditorBarLayout.forWidth` — `phone` (<760, tools move to the bottom `EditorToolDock`), `stacked` (<1240, title row + tool row), `single` (≥1240, one row with a centred tool group).
- `EditorTopBar.preferredSize` must stay **exactly** the sum of its painted row heights, or the toolbar overflows. Row separators are therefore borders *inside* rows, never `Divider` widgets. `test/editor_top_bar_test.dart` locks this down.

## Imports
Only **PDFs and images** become annotatable pages. Word/PowerPoint/Excel files are
accepted by the picker purely so selecting one produces a real explanation
(`UnsupportedImportFormat` -> `ConvertToPdfDialog`) rather than a greyed-out file:
the app that made the document exports a better PDF than any converter could, in
one menu item. Server-side conversion (Gotenberg/LibreOffice) was built and then
removed — every free always-on 1 GB container host disappeared during 2026, and
the feature is not worth a monthly bill.

## Key conventions / gotchas
- Drift row classes are renamed to avoid Flutter clashes: table `NotePages` -> row `NotePage` (vs Flutter's `Page`); table `CanvasElements` -> row `CanvasElement` (vs Flutter's `Element`).
- After editing `lib/core/db/tables.dart` or `database.dart`, regenerate: `dart run build_runner build`.
- Generated `database.g.dart` is `part of database.dart`, so any type it references (enums, `MarginSpec`, `MarginSpecConverter`) must be imported into `database.dart` itself.
- Do NOT import `package:drift/native.dart` in app code — it pulls in `dart:ffi` and breaks the web build. Tests inject `NativeDatabase.memory()` via the `AppDatabase([executor])` constructor.
- **MarginSpec** (`core/models/margin_spec.dart`) is the extension point for the adjustable-margins feature: it's per-page (stored on `NotePages.marginSpec` as JSON), rendered by `PaperPainter`, and edited via `PageSettingsSheet` -> `EditorController.setMargins`.
- Ink model: strokes store points as packed little-endian Float32 triples (x, y, pressure). Per-page in-memory strokes live in `EditorController`; undo/redo is per-page.

## Flashcards (premium)

Spaced repetition over decks generated from a document, or written by hand.

- **SM-2 lives in `features/flashcards/srs.dart` as pure functions.** No drift,
  no Riverpod, `now` injected. Scheduling is invisible until weeks later, so it
  is pinned by `test/flashcards_srs_test.dart` rather than eyeballed. One
  deliberate deviation from the paper: `again` makes a card due immediately
  instead of in one day, so a failed card returns in the same sitting.
- **SM-2 state is columns on `Flashcards`, not a separate review table.** A deck
  belongs to one account, so there is no second learner whose schedule could
  differ; keeping them on the row means a card and its schedule sync as one
  record and cannot disagree.
- **One sync record per card, never a blob on the deck.** A review touches one
  card, and last-writer-wins on a whole-deck document would lose every answer
  made on another device in the same evening.
- **A review does not mark the deck dirty.** Nothing the deck tile displays
  changes, and touching it would push a redundant deck record per card answered.
- **Deletes are soft, like everywhere else here.** A hard delete leaves the
  other device nothing to replicate, so the card reappears on the next pull.
- **`cardCount` is stored; due counts are not.** "Due" is a function of the
  clock and would be wrong by morning. The list computes it from one query for
  all cards, not a count per tile.
- **Generation reuses `/ai/generate`** with `operation: 'flashcards'` — no new
  Worker route, so the budget ceiling, rate limit, response cache and usage
  ledger all apply unchanged. Prompt building and parsing are pure functions:
  the real failure is a model returning *almost* the right shape, and that is
  only reproducible from a fixture.
- **Gating is metered at every tier** (`canGenerateFlashcardDeck`), unlike
  `canGenerateQuiz` which hard-stops free accounts at zero. Studying is never
  gated — taking away cards someone has weeks of history on reads as
  confiscation, not as a trial ending.

## Milestones
M0 scaffold ✓ · M1 library ✓ · M2 editor/paper/pages/margins (core done) · M3 ink engine (core done) · M4 selection & shapes · M5 text & images · M6 PDF · M7 export/share · M8 OCR search · M9 Neon sync · M10 settings/polish · M11 adjustable-margins feature handoff · M12 flashcards (core done; editor entry point pending).
