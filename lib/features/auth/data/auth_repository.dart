import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/neon_bootstrap.dart';
import 'auth_models.dart';
import 'neon_auth_session.dart';

export 'auth_models.dart';

/// Preferences key for the app's own session.
const String kAppPersistSessionKey = 'notably_session';

/// Wraps [NeonAuthSession] for the note-taking app.
///
/// The public surface is unchanged from the Supabase build on purpose — every
/// screen, provider and widget that called `signInWithEmail`, `idToken()` or
/// `authStateChanges()` still does, so the migration did not have to touch the
/// UI. What changed is underneath: there is no gotrue client, and tokens come
/// from the Worker's `/auth/*` proxy.
///
/// Two things got simpler rather than harder:
///
///  - The ~80 lines of `AuthException` string-sniffing are gone. The Worker
///    normalises upstream errors into sentences meant for a sign-in screen,
///    so there is one place to fix a confusing message instead of two.
///  - None of the old copy that told users to go and click around in the
///    Supabase dashboard survives. A misconfigured backend now says which
///    `.env` value is missing (see [initNeon]).
class AuthRepository {
  AuthRepository({required NeonAuthSession session}) : _session = session;

  /// Builds a repository with the app's storage key and platform OAuth opener.
  ///
  /// Synchronous on purpose: `authRepositoryProvider` is a plain `Provider`,
  /// and making it async would ripple through every `ref.watch` of it. The
  /// stored session is read in the background and everything that needs it
  /// waits internally — see [NeonAuthSession.restore].
  factory AuthRepository.withPrefs(SharedPreferences prefs) {
    return AuthRepository(
      session: NeonAuthSession(
        endpoint: kWorkerEndpoint,
        prefs: prefs,
        persistKey: kAppPersistSessionKey,
        openOAuth: _openOAuth,
      ),
    );
  }

  /// Completes once the stored session has been read.
  Future<void> get ready => _session.restore();

  Future<void> dispose() => _session.dispose();

  final NeonAuthSession _session;

  /// Native return URL. Must match the Android intent filter, the iOS URL type,
  /// and the Worker's `AUTH_REDIRECT_ALLOWLIST`.
  static const String nativeOAuthRedirect = kNativeOAuthRedirect;

  /// Scheme half of [nativeOAuthRedirect], which is what the mobile browser
  /// session matches on.
  static const String _callbackScheme = 'notably';

  // ---- Session -------------------------------------------------------------

  /// Emits the current user, or null when signed out.
  Stream<AppUser?> authStateChanges() => _session.authStateChanges();

  AppUser? get currentUser => _session.currentUser;

  /// Bearer token for the Worker (file sync, billing, admin) and the Data API.
  Future<String?> idToken({bool forceRefresh = false}) =>
      _session.accessToken(forceRefresh: forceRefresh);

  /// Honours "keep me signed in" — see [NeonAuthSession.applyPersistence].
  Future<void> applyPersistence({required bool keepSignedIn}) =>
      _session.applyPersistence(keepSignedIn: keepSignedIn);

  Future<void> signOut() => _session.signOut();

  // ---- Email + password ----------------------------------------------------

  Future<AuthResult> signInWithEmail(String email, String password) =>
      _session.signInWithEmail(email, password);

  Future<AuthResult> signUpWithEmail(
    String email,
    String password, {
    String? displayName,
  }) =>
      _session.signUpWithEmail(email, password, displayName: displayName);

  /// The Worker decides where the emailed link lands -- its own reset page --
  /// so the app no longer passes a redirect: nothing in the app could take a
  /// new password, and the email is often opened on another device anyway.
  Future<void> sendPasswordReset(String email) =>
      _session.sendPasswordReset(email);

  // ---- Google --------------------------------------------------------------

  /// Signs in with Google.
  ///
  /// On mobile this completes here: the browser session hands the callback URL
  /// straight back. On web it returns null and the page navigates away — the
  /// session is picked up by [completeOAuthRedirect] on the next load, which
  /// `sign_in_screen.dart` already calls with `Uri.base`.
  Future<AuthResult?> signInWithGoogle() async {
    if (kIsWeb) {
      final url = await _session.googleAuthorizeUrl(oauthRedirect());
      final launched = await launchUrl(
        Uri.parse(url),
        webOnlyWindowName: '_self',
      );
      if (!launched) {
        throw const AuthFailure('Could not open Google sign-in.');
      }
      return null;
    }

    return _session.signInWithGoogle(
      redirect: nativeOAuthRedirect,
      callbackScheme: _callbackScheme,
    );
  }

  /// Finishes a redirect carrying tokens back from the Worker.
  Future<AuthResult?> completeOAuthRedirect(Uri uri) =>
      _session.completeOAuthRedirect(uri);

  /// Holds a browser session open for the OAuth round trip.
  ///
  /// `ASWebAuthenticationSession` on iOS and a Custom Tab on Android, both of
  /// which return the callback URL directly — so there is no app-wide deep
  /// link listener to wire up, and a cancelled sign-in is just a null.
  static Future<Uri?> _openOAuth(Uri authorizeUrl, String callbackScheme) async {
    try {
      final result = await FlutterWebAuth2.authenticate(
        url: authorizeUrl.toString(),
        callbackUrlScheme: callbackScheme,
      );
      return Uri.parse(result);
    } on PlatformException {
      // The user dismissed the sheet. Not an error worth a dialog.
      return null;
    }
  }
}
