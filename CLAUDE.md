# Notably — GoodNotes-style note-taking app

Cross-platform (Android/iOS/web) note-taking app built with **Flutter**, replicating GoodNotes. The owner is adding one custom feature: **adjustable / extendable page margins** — the codebase is structured so that is an additive change, not a rewrite.

## Stack
- **Flutter** (Material 3), **Riverpod** for state, **go_router** for navigation.
- **drift** (SQLite) for local persistence; binary assets on disk via `path_provider`.
- **perfect_freehand** for pressure-variable ink geometry, rendered via `CustomPainter`.
- Planned: `pdfx` (PDF), `google_mlkit_digital_ink_recognition` (OCR search), Neon (Postgres) sync behind a thin REST API.
- Cloud: Firestore for notes, **Cloudflare R2 behind a Worker** (`worker/`) for binaries.

## Commands
- Run (Chrome, loads `.env`): `./scripts/run-chrome.sh` or `./scripts/run-chrome.ps1`
- Run: `flutter run -d <device>` (Android device/emulator recommended for stylus).
- Analyze: `flutter analyze`
- Tests: `flutter test --exclude-tags=native-pdf` (377 tests, ~15s)
- Worker tests: `cd worker && npm test` (vitest; billing, AI gateway, account
  deletion, CORS, wrangler config)
  - The flag skips `test/pdf_page_text_test.dart`, tagged `native-pdf` because
    pdfrx's native engine never loads under `flutter test` and those four tests
    hang until they time out at 30s. Run them with `flutter drive` instead.
  - Run the whole suite, not a hand-written list of files. This line used to
    name eight files and had drifted to a quarter of the tests, so changes to
    sync, outline extraction and quiz parsing were landing untested.
  - Note: DB-backed widget tests are NOT run under `flutter test` — `sqlite3_flutter_libs` (native) isn't available there and unsettled spinners hang `pumpAndSettle`. Keep tests either pure-Dart or DB-injected.
- Web: use the Chrome script above so `--dart-define-from-file=.dart_defines.json` is always passed. `sqlite3.wasm` + `drift_worker.js` live in `web/`.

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

## Milestones
M0 scaffold ✓ · M1 library ✓ · M2 editor/paper/pages/margins (core done) · M3 ink engine (core done) · M4 selection & shapes · M5 text & images · M6 PDF · M7 export/share · M8 OCR search · M9 Neon sync · M10 settings/polish · M11 adjustable-margins feature handoff.
