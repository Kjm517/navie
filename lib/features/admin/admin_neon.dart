import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/neon_bootstrap.dart';
import '../auth/data/neon_auth_session.dart';

/// Staff session for the admin console, deliberately separate from the app's.
///
/// ## The hazard this used to work around, and no longer has to
///
/// Under Supabase this could not be a second `SupabaseClient`, and the reason
/// was subtle enough to be worth keeping on the record. gotrue synchronises
/// sessions between clients over a web `BroadcastChannel` whose name derives
/// from the project URL alone:
///
/// ```dart
/// final broadcastKey = "sb-${Uri.parse(_url).host.split(".").first}-auth-token";
/// ```
///
/// Two clients against one project therefore shared a channel no matter how
/// their storage was configured. Signing in on the admin client broadcast
/// `SIGNED_IN`, the app's client adopted the session, and the note-taking app
/// silently became logged in as the staff account. The channel is started
/// unconditionally in the `GoTrueClient` constructor, so there was nothing to
/// switch off — hence a hand-rolled GoTrue REST client living here.
///
/// None of that applies now. [NeonAuthSession] is plain HTTP against the
/// Worker with its own `SharedPreferences` key and no cross-client channel of
/// any kind, so two instances share nothing. The separation below is now just
/// what it always should have been: a second session, because staff access is
/// a different identity from the signed-in note-taker.
typedef AdminAuth = NeonAuthSession;

/// Preferences key holding the staff session, distinct from the app's.
const String kAdminPersistSessionKey = 'notably_admin_session';

AdminAuth? _adminAuth;
var _adminReady = false;

bool get adminNeonReady => _adminReady && neonReady;

/// The staff session. Throws if [initAdminNeon] has not run.
AdminAuth get adminAuth {
  final auth = _adminAuth;
  if (auth == null) {
    throw StateError('Admin auth is not initialized.');
  }
  return auth;
}

Future<void> initAdminNeon() async {
  if (!neonReady || _adminReady) return;
  try {
    final auth = NeonAuthSession(
      endpoint: kWorkerEndpoint,
      prefs: await SharedPreferences.getInstance(),
      persistKey: kAdminPersistSessionKey,
      // No OAuth opener: staff sign in with email and password only, as
      // before. A console account is provisioned from Team, not self-served.
    );
    await auth.restore();
    _adminAuth = auth;
    _adminReady = true;
  } catch (e) {
    debugPrint('Admin auth init failed: $e');
    _adminReady = false;
  }
}

/// Bearer token for admin Worker and Data API calls, refreshed if stale.
Future<String?> adminAccessToken() async {
  if (!_adminReady) return null;
  return _adminAuth?.accessToken();
}

Future<void> disposeAdminNeon() async {
  await _adminAuth?.dispose();
  _adminAuth = null;
  _adminReady = false;
}
