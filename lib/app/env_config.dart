/// Compile-time configuration from `.env` via `--dart-define-from-file`.
///
/// Copy `.env.example` → `.env`, then run `./scripts/sync-env.sh` (or use
/// VS Code launch configs which sync automatically).
class EnvConfig {
  EnvConfig._();

  /// Cloudflare Worker URL for R2 file sync (PDFs/images).
  static const fileEndpoint = String.fromEnvironment(
    'NOTABLY_FILE_ENDPOINT',
    defaultValue: '',
  );

  /// Google Gemini API key for AI features (OCR, search, etc.).
  static const geminiApiKey = String.fromEnvironment(
    'GEMINI_API_KEY',
    defaultValue: '',
  );

  /// Neon Data API root for the branch (PostgREST-compatible).
  static const neonDataApiUrl = String.fromEnvironment(
    'NEON_DATA_API_URL',
    defaultValue: '',
  );

  /// Managed Better Auth base URL.
  ///
  /// The app never calls this directly — it signs in through the Worker's
  /// `/auth/*` proxy, and the Worker verifies the resulting tokens against
  /// this instance's JWKS. Read here only so the app can tell whether the
  /// backend is configured at all.
  static const neonAuthBaseUrl = String.fromEnvironment(
    'NEON_AUTH_BASE_URL',
    defaultValue: '',
  );

  static bool get hasFileSync => fileEndpoint.isNotEmpty;
  static bool get hasGemini => geminiApiKey.isNotEmpty;
}
