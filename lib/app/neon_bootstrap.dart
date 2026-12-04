import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';

import 'env_config.dart';

/// Configuration for the Neon backend, and the Worker that fronts it.
///
/// Replaces `neon_bootstrap.dart`. There is no SDK to initialise here —
/// the app talks to the Cloudflare Worker over plain HTTP for auth and to the
/// Neon Data API over PostgREST for data, so "bootstrap" is only a matter of
/// resolving URLs and saying clearly why sync is unavailable when they are
/// missing.
///
/// As before, the app is fully usable without any of this: notes stay local
/// and sign-in/sync stay switched off.

/// Base URL of the Cloudflare Worker (file sync, billing, admin, and now the
/// `/auth/*` proxy).
///
/// Resolved in this order, so a deployment does not depend on remembering a
/// build flag:
///   1. `NOTABLY_FILE_ENDPOINT` in `.env` — set this to your own worker
///   2. `--dart-define=NOTABLY_FILE_ENDPOINT=...` / [EnvConfig]
///   3. the default below
///
/// Every worker lives on its own account subdomain, so the default only works
/// for the account it was deployed from: point this at yours or the app talks
/// to a worker that will refuse it, and files silently never move.
/// Setting it to an empty value disables file sync; notes still replicate.
const String _kDefaultWorkerEndpoint =
    'https://notably-files.notably.workers.dev';

String get kWorkerEndpoint => _workerEndpoint().url;

/// Whether [kWorkerEndpoint] came from configuration rather than the default.
bool get kWorkerEndpointConfigured => _workerEndpoint().configured;

({String url, bool configured}) _workerEndpoint() {
  String? fromEnv;
  try {
    fromEnv = dotenv.env['NOTABLY_FILE_ENDPOINT'];
  } catch (_) {
    // .env not loaded (tests): fall through to the compile-time value.
  }
  if (fromEnv != null) return (url: _trimEndpoint(fromEnv), configured: true);

  const fromDefine = String.fromEnvironment('NOTABLY_FILE_ENDPOINT');
  if (fromDefine.isNotEmpty) {
    return (url: _trimEndpoint(fromDefine), configured: true);
  }
  return (url: _kDefaultWorkerEndpoint, configured: false);
}

/// Requests are built as `$endpoint/file?...`, so a trailing slash would send
/// them to `//file` and the worker would not match the route.
String _trimEndpoint(String raw) {
  final value = raw.trim();
  return value.endsWith('/') ? value.substring(0, value.length - 1) : value;
}

/// Neon Data API root for this build (PostgREST-compatible).
String get kNeonDataApiUrl => _resolve('NEON_DATA_API_URL', EnvConfig.neonDataApiUrl);

/// Managed Better Auth base URL.
///
/// The app never calls this directly — the Worker does, and verifies the
/// resulting tokens against its JWKS. It is read here only so the app can tell
/// whether the backend is configured at all.
String get kNeonAuthBaseUrl => _resolve('NEON_AUTH_BASE_URL', EnvConfig.neonAuthBaseUrl);

String _resolve(String key, String compileTime) {
  try {
    final value = dotenv.env[key]?.trim() ?? '';
    if (value.isNotEmpty) return _trimEndpoint(value);
  } catch (_) {
    // .env not loaded — fall through.
  }
  if (compileTime.isNotEmpty) return _trimEndpoint(compileTime);
  return '';
}

/// Whether auth and sync are available this run.
bool get neonReady => _ready;
bool _ready = false;

/// Why auth/sync is unavailable (shown on sign-in / settings).
String? get neonError => _error;
String? _error;

/// Checks that everything the cloud path needs is configured.
///
/// Nothing to initialise, so this cannot fail at the network level — which is
/// the point. The Supabase build could only discover a bad URL by trying to
/// use it, several screens later; here a misconfiguration is known before the
/// first frame and says exactly which value is missing.
Future<void> initNeon() async {
  final missing = <String>[
    // Configured, not merely non-empty. Sign-in and sign-up POST passwords to
    // this Worker, and falling back to the checked-in default sent a
    // misconfigured build's passwords to a Worker on someone else's account.
    // It would refuse them -- after receiving them. Under Supabase the SDK
    // talked to the configured project, so this is new exposure the
    // migration created, and a build that has not named its Worker stays
    // local-only rather than guessing.
    if (kWorkerEndpoint.isEmpty || !kWorkerEndpointConfigured)
      'NOTABLY_FILE_ENDPOINT',
    if (kNeonDataApiUrl.isEmpty) 'NEON_DATA_API_URL',
    if (kNeonAuthBaseUrl.isEmpty) 'NEON_AUTH_BASE_URL',
  ];

  if (missing.isNotEmpty) {
    _error = 'Add ${missing.join(', ')} to .env';
    _ready = false;
    debugPrint('Neon unavailable, running local-only: $_error');
    return;
  }

  _error = null;
  _ready = true;
}

/// Supplies a current bearer token, registered once the auth session exists.
///
/// A few long-standing call sites — `file_sync.dart`, `user_telemetry.dart`,
/// `paymongo_billing.dart` — reach for a token without having a provider
/// handy, exactly as they did with Supabase's `supabaseAccessToken()`. Keeping
/// that shape means the migration did not have to rewire three unrelated
/// features; only the implementation behind it changed.
Future<String?> Function({bool forceRefresh})? _tokenSupplier;

void registerAccessTokenSupplier(
  Future<String?> Function({bool forceRefresh}) supplier,
) {
  _tokenSupplier = supplier;
}

/// Clears the global supplier, but only if [supplier] still holds it.
///
/// A disposed repository left its supplier registered, so a later global
/// token request could be answered by a session that no longer exists. The
/// identity check stops a disposed repository from clearing the supplier of
/// the one that replaced it.
void unregisterAccessTokenSupplier(
  Future<String?> Function({bool forceRefresh}) supplier,
) {
  if (identical(_tokenSupplier, supplier)) _tokenSupplier = null;
}

/// Current access token for Worker / billing / admin Bearer calls.
Future<String?> neonAccessToken({bool forceRefresh = false}) async {
  final supplier = _tokenSupplier;
  if (supplier == null) return null;
  return supplier(forceRefresh: forceRefresh);
}

/// The redirect the OAuth flow returns to.
///
/// On web this is the app's own origin, so the token fragment lands back on a
/// page that can read it. On mobile it is a custom scheme registered in
/// `AndroidManifest.xml` and `Info.plist`.
///
/// Whatever this returns must be covered by the Worker's
/// `AUTH_REDIRECT_ALLOWLIST`, or `/auth/google/start` refuses the request —
/// deliberately, since the Worker sends tokens to this URL.
String oauthRedirect() {
  if (kIsWeb) return Uri.base.origin;
  return kNativeOAuthRedirect;
}

/// Native return URL. Must stay in step with the Android intent filter and the
/// iOS URL type, and be listed in the Worker's allowlist.
const String kNativeOAuthRedirect = 'notably://auth/callback';
