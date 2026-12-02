import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_models.dart';

/// An authenticated session against the Worker's `/auth/*` proxy.
///
/// The Worker owns the Managed Better Auth cookie and hands this class two
/// tokens: an opaque `session_token` that lives for weeks, and a short-lived
/// `access_token` (a JWT) for the Neon Data API. This class stores the first,
/// refreshes the second lazily, and tells listeners who is signed in.
///
/// Used twice over, with different [persistKey]s: once for the app, once for
/// the admin console's separate staff session. That separation is why this is
/// a class you instantiate rather than a singleton.
///
/// Note what is *gone* relative to the Supabase build. There is no gotrue
/// client, so there is no web `BroadcastChannel` keyed on the project URL
/// syncing sessions between clients behind our back — the bug that once let
/// signing into the admin console silently sign the note app in as staff.
/// Two instances of this class share nothing but the Worker.
class NeonAuthSession {
  NeonAuthSession({
    required String endpoint,
    required SharedPreferences prefs,
    required this.persistKey,
    http.Client? client,
    Future<Uri?> Function(Uri authorizeUrl, String callbackScheme)? openOAuth,
  })  : _endpoint = endpoint.replaceAll(RegExp(r'/+$'), ''),
        _prefs = prefs,
        _client = client ?? http.Client(),
        _openOAuth = openOAuth {
    // Started here, not awaited by the caller, so the session can be built
    // from a synchronous Riverpod provider. Everything that depends on the
    // stored session awaits [_restored] first, which closes the race where a
    // restore finishing before anyone subscribed left the app looking signed
    // out until the next hot reload.
    _restored = _restore();
  }

  late final Future<void> _restored;

  final String _endpoint;
  final SharedPreferences _prefs;
  final http.Client _client;

  /// SharedPreferences key holding this session. Distinct per consumer.
  final String persistKey;

  /// Opens [authorizeUrl] and resolves with the callback URI.
  ///
  /// Injected because the right mechanism differs per platform — an
  /// `ASWebAuthenticationSession` / Custom Tab on mobile, a full-page redirect
  /// on web — and because tests need neither.
  final Future<Uri?> Function(Uri authorizeUrl, String callbackScheme)?
      _openOAuth;

  final _users = StreamController<AppUser?>.broadcast();

  String? _sessionToken;
  String? _accessToken;
  DateTime? _expiresAt;
  AppUser? _user;
  bool _persist = true;

  /// Refresh this far before actual expiry, so a slow request cannot start
  /// with a token that dies mid-flight.
  static const Duration _refreshSkew = Duration(seconds: 60);

  AppUser? get currentUser => _user;

  /// Emits the current user once the stored session has been read, then on
  /// every change.
  Stream<AppUser?> authStateChanges() async* {
    await _restored;
    yield _user;
    yield* _users.stream;
  }

  // ---- Lifecycle -----------------------------------------------------------

  /// Completes once the stored session has been read from disk.
  ///
  /// The read starts in the constructor; this is for callers that want to be
  /// sure it has finished before asking who is signed in.
  Future<void> restore() => _restored;

  /// Reloads a stored session.
  ///
  /// An expired access token is still worth keeping: the session token usually
  /// outlives it by weeks, and [accessToken] will mint a fresh one on demand.
  Future<void> _restore() async {
    final raw = _prefs.getString(persistKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final stored = jsonDecode(raw) as Map<String, dynamic>;
      _sessionToken = stored['session_token'] as String?;
      _accessToken = stored['access_token'] as String?;
      final expiresAt = (stored['expires_at'] as num?)?.toInt();
      _expiresAt = expiresAt != null
          ? DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000)
          : null;
      final user = stored['user'];
      if (user is Map) _user = _toUser(user.cast<String, dynamic>());
      if (_user != null) _users.add(_user);
    } catch (e) {
      debugPrint('Session restore failed: $e');
      await _prefs.remove(persistKey);
    }
  }

  /// Honours "keep me signed in".
  ///
  /// The Supabase build could not implement this on mobile — the SDK always
  /// persisted a login, so `main.dart` had to sign the user out on cold start
  /// to fake it. Owning the storage means the choice can simply be respected:
  /// turning it off drops what is on disk now and keeps the live session in
  /// memory only.
  Future<void> applyPersistence({required bool keepSignedIn}) async {
    _persist = keepSignedIn;
    if (!keepSignedIn) {
      await _prefs.remove(persistKey);
    } else if (_sessionToken != null) {
      await _save();
    }
  }

  Future<void> dispose() async {
    await _users.close();
    _client.close();
  }

  // ---- Email + password ----------------------------------------------------

  Future<AuthResult> signInWithEmail(String email, String password) async {
    final session = await _post('sign-in', {
      'email': email.trim(),
      'password': password,
    });
    return AuthResult(user: await _apply(session));
  }

  Future<AuthResult> signUpWithEmail(
    String email,
    String password, {
    String? displayName,
  }) async {
    final name = displayName?.trim();
    final session = await _post('sign-up', {
      'email': email.trim(),
      'password': password,
      if (name != null && name.isNotEmpty) 'name': name,
    });
    return AuthResult(user: await _apply(session), isNewUser: true);
  }

  Future<void> sendPasswordReset(String email, {String? redirect}) async {
    await _post('password-reset', {
      'email': email.trim(),
      if (redirect != null && redirect.isNotEmpty) 'redirect': redirect,
    });
  }

  // ---- Google --------------------------------------------------------------

  /// Runs the Google flow and returns the resulting session.
  ///
  /// On mobile the injected opener holds the browser session open and returns
  /// the callback URI directly. On web the opener navigates the page away and
  /// never returns — completion happens on the next cold start, through
  /// [completeOAuthRedirect].
  /// Asks the Worker to start a Google flow and returns the URL to open.
  ///
  /// Split out so the web path can navigate the whole page away — there is no
  /// callback to await there, because completion happens on the next load.
  Future<String> googleAuthorizeUrl(String redirect) async {
    final body = await _post('google/start', {'redirect': redirect});
    final url = body['url'] as String?;
    if (url == null || url.isEmpty) {
      throw const AuthFailure('Could not start Google sign-in.');
    }
    return url;
  }

  Future<AuthResult?> signInWithGoogle({
    required String redirect,
    required String callbackScheme,
  }) async {
    final opener = _openOAuth;
    if (opener == null) {
      throw const AuthFailure('Google sign-in is not available on this build.');
    }

    final url = await googleAuthorizeUrl(redirect);
    final callback = await opener(Uri.parse(url), callbackScheme);
    if (callback == null) {
      throw const AuthFailure('Google sign-in was cancelled.');
    }
    final result = await completeOAuthRedirect(callback);
    if (result == null) {
      throw const AuthFailure('Google sign-in did not return a session.');
    }
    return result;
  }

  /// Finishes a redirect that carries tokens back from the Worker.
  ///
  /// The Worker puts them in the URL **fragment**, not the query string: a
  /// fragment is never sent to a server, so the tokens stay out of access logs
  /// and `Referer` headers. The query string is still read as a fallback, so a
  /// platform that rewrites fragments cannot strand a sign-in.
  Future<AuthResult?> completeOAuthRedirect(Uri uri) async {
    final params = <String, String>{
      ...uri.queryParameters,
      ...Uri.splitQueryString(uri.fragment),
    };

    final error = params['error'];
    if (error != null && error.isNotEmpty) {
      throw AuthFailure(switch (error) {
        'no_session' => 'Google sign-in did not complete. Try again.',
        'no_token' =>
          'Signed in with Google, but the session could not be used. Try again.',
        _ => 'Google sign-in failed ($error).',
      });
    }

    final sessionToken = params['session_token'];
    if (sessionToken == null || sessionToken.isEmpty) return null;

    // The fragment carries a token that is already minted, but it may have
    // been sitting in a restored browser tab for a while — so take the user
    // record from a fresh refresh rather than trusting the URL for identity.
    _sessionToken = sessionToken;
    final session = await _post('refresh', {'session_token': sessionToken});
    final user = await _apply(session);
    return AuthResult(user: user, isNewUser: _createdRecently(session));
  }

  // ---- Tokens --------------------------------------------------------------

  /// A valid Data API / Worker bearer token, refreshing when the current one
  /// is spent.
  Future<String?> accessToken({bool forceRefresh = false}) async {
    await _restored;
    final expires = _expiresAt;
    if (!forceRefresh &&
        _accessToken != null &&
        expires != null &&
        DateTime.now().isBefore(expires.subtract(_refreshSkew))) {
      return _accessToken;
    }

    final sessionToken = _sessionToken;
    if (sessionToken == null) return null;

    try {
      final session = await _post('refresh', {'session_token': sessionToken});
      await _apply(session);
      return _accessToken;
    } on AuthFailure catch (e) {
      // A session the Worker rejects is not coming back. Drop it so the UI
      // asks for a fresh sign-in instead of retrying forever.
      debugPrint('Token refresh failed, ending session: $e');
      await signOut();
      return null;
    }
  }

  Future<void> signOut() async {
    final sessionToken = _sessionToken;
    _sessionToken = null;
    _accessToken = null;
    _expiresAt = null;
    _user = null;
    await _prefs.remove(persistKey);
    _users.add(null);

    if (sessionToken != null) {
      // Best effort, and deliberately after the local state is already gone:
      // a failure here must not leave the app looking signed in.
      try {
        await _post('sign-out', {'session_token': sessionToken});
      } catch (e) {
        debugPrint('Sign-out call failed: $e');
      }
    }
  }

  // ---- Plumbing ------------------------------------------------------------

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, Object?> body,
  ) async {
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$_endpoint/auth/$path'),
        headers: const {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode(body),
      );
    } catch (e) {
      throw const AuthFailure('Network error. Check your connection.');
    }

    Map<String, dynamic> decoded;
    try {
      decoded = (jsonDecode(response.body) as Map).cast<String, dynamic>();
    } catch (_) {
      decoded = const {};
    }

    if (response.statusCode >= 300) {
      // The Worker already turns upstream codes into sentences meant for a
      // sign-in screen, which is why there is no string-sniffing left here.
      final message = decoded['error'] as String?;
      throw AuthFailure(
        message?.isNotEmpty == true
            ? message!
            : 'Could not sign in (${response.statusCode}).',
      );
    }
    return decoded;
  }

  Future<AppUser> _apply(Map<String, dynamic> session) async {
    final access = session['access_token'] as String?;
    final sessionToken = session['session_token'] as String?;
    if (access == null || access.isEmpty) {
      throw const AuthFailure('Sign-in did not return a session.');
    }
    _accessToken = access;
    _sessionToken = sessionToken ?? _sessionToken;

    final expiresAt = (session['expires_at'] as num?)?.toInt();
    _expiresAt = expiresAt != null
        ? DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000)
        : DateTime.now().add(const Duration(minutes: 5));

    final raw = session['user'];
    if (raw is Map) _user = _toUser(raw.cast<String, dynamic>());
    final user = _user;
    if (user == null || user.uid.isEmpty) {
      throw const AuthFailure('Sign-in did not return an account.');
    }

    if (_persist) await _save();
    _users.add(user);
    return user;
  }

  Future<void> _save() async {
    await _prefs.setString(
      persistKey,
      jsonEncode({
        'session_token': _sessionToken,
        'access_token': _accessToken,
        'expires_at': _expiresAt == null
            ? null
            : _expiresAt!.millisecondsSinceEpoch ~/ 1000,
        'user': _user == null
            ? null
            : {
                'id': _user!.uid,
                'email': _user!.email,
                'name': _user!.displayName,
                'image': _user!.photoUrl,
              },
      }),
    );
  }

  AppUser _toUser(Map<String, dynamic> user) {
    return AppUser(
      uid: (user['id'] ?? user['uid']) as String? ?? '',
      email: user['email'] as String?,
      displayName: (user['name'] ?? user['display_name']) as String?,
      photoUrl: (user['image'] ?? user['avatar_url']) as String?,
    );
  }

  /// Whether this account was created in the last few minutes.
  ///
  /// The only signal available for "is this a first Google sign-in", since
  /// OAuth returns an ordinary session either way. Used to decide whether to
  /// show onboarding, so being slightly wrong is cosmetic.
  bool _createdRecently(Map<String, dynamic> session) {
    final raw = session['user'];
    if (raw is! Map) return false;
    final createdAt = raw['created_at'] as String?;
    if (createdAt == null) return false;
    final created = DateTime.tryParse(createdAt);
    if (created == null) return false;
    return DateTime.now()
            .toUtc()
            .difference(created.toUtc())
            .inMinutes
            .abs() <
        10;
  }
}
