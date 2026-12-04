import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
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

  /// Bumped whenever the signed-in account changes. In-flight refreshes carry
  /// the value they started with, so a late response cannot act on a session
  /// that has since been replaced.
  int _generation = 0;

  /// Refresh this far before actual expiry, so a slow request cannot start
  /// with a token that dies mid-flight.
  static const Duration _refreshSkew = Duration(seconds: 60);

  AppUser? get currentUser => _user;

  /// Emits the current user once the stored session has been read, then on
  /// every change.
  ///
  /// Subscribes *before* reading [_user], and buffers anything that arrives
  /// while the snapshot is being delivered. `yield` then `yield*` looks
  /// equivalent and is not: a broadcast controller drops events with no
  /// listener attached, so a sign-in completing between the two left the
  /// listener believing it was signed out while [currentUser] disagreed.
  Stream<AppUser?> authStateChanges() async* {
    final buffered = StreamController<AppUser?>();
    final sub = _users.stream.listen(buffered.add, onDone: buffered.close);
    try {
      await _restored;
      yield _user;
      yield* buffered.stream;
    } finally {
      await sub.cancel();
      // Deliberately not awaited. close() on a single-subscription controller
      // that was never listened to returns a future that completes only once
      // something listens — and when the consumer took just the first event,
      // nothing ever will. Awaiting it hung every caller of .first.
      unawaited(buffered.close());
    }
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
    // The client first, and the stream without waiting: close() on a
    // broadcast controller completes only once every listener is done, and a
    // paused listener would otherwise keep the HTTP client open for good.
    _client.close();
    unawaited(_users.close());
  }

  // ---- Email + password ----------------------------------------------------

  Future<AuthResult> signInWithEmail(String email, String password) async {
    final generation = _generation;
    await _abandonPendingOAuth();
    final session = await _post('sign-in', {
      'email': email.trim(),
      'password': password,
    });
    return AuthResult(user: await _apply(session, startedAt: generation));
  }

  Future<AuthResult> signUpWithEmail(
    String email,
    String password, {
    String? displayName,
  }) async {
    final generation = _generation;
    await _abandonPendingOAuth();
    final name = displayName?.trim();
    final session = await _post('sign-up', {
      'email': email.trim(),
      'password': password,
      if (name != null && name.isNotEmpty) 'name': name,
    });
    return AuthResult(
      user: await _apply(session, startedAt: generation),
      isNewUser: true,
    );
  }

  Future<void> sendPasswordReset(String email) async {
    await _post('password-reset', {'email': email.trim()});
  }

  /// Drops the verifier of a Google flow that was started and not finished.
  ///
  /// Choosing email instead is a decision about which account this device
  /// uses. Leaving the verifier in place let that abandoned Google flow
  /// complete later -- a tab returning, a deep link arriving late -- and
  /// replace the account the user had just signed into.
  Future<void> _abandonPendingOAuth() => _prefs.remove(_stateKey);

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
    // PKCE. The verifier stays on this device; only its SHA-256 goes to the
    // Worker, which binds the code it later mints to that hash.
    //
    // A plain nonce was not enough: it stopped a crafted callback URL, but
    // the fragment still carried a reusable session token, so anyone who saw
    // the URL could replay it against /auth/refresh and get the session. Now
    // the fragment carries a code that is worthless without the verifier.
    final verifier = _mintVerifier();
    await _prefs.setString(_stateKey, verifier);

    final body = await _post('google/start', {
      'redirect': redirect,
      'challenge': _challengeFor(verifier),
    });
    final url = body['url'] as String?;
    if (url == null || url.isEmpty) {
      throw const AuthFailure('Could not start Google sign-in.');
    }
    return url;
  }

  /// Preferences key holding the pending PKCE verifier, per session instance.
  String get _stateKey => '${persistKey}_oauth_verifier';

  static String _mintVerifier() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static String _challengeFor(String verifier) =>
      base64Url.encode(sha256.convert(utf8.encode(verifier)).bytes)
          .replaceAll('=', '');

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
      await _prefs.remove(_stateKey);
      throw AuthFailure(switch (error) {
        'no_session' => 'Google sign-in did not complete. Try again.',
        'no_token' =>
          'Signed in with Google, but the session could not be used. Try again.',
        'exchange_unavailable' =>
          'Google sign-in could not start securely. Update the app and try '
              'again.',
        'expired' => 'That Google sign-in expired or was already used. '
            'Try again.',
        'wrong_browser' => 'Google sign-in finished in a different browser '
            'from the one that started it. Try again, and finish it in the '
            'same browser.',
        _ => 'Google sign-in failed ($error).',
      });
    }

    final code = params['code'];
    if (code == null || code.isEmpty) return null;

    // Taken before the first await. Taking it after the verifier removal
    // below let a sign-out or email sign-in that ran during that await go
    // unnoticed: the callback adopted the *new* generation and installed its
    // account over the one the user had just chosen, or straight after they
    // signed out.
    final generation = _generation;

    // Consumed whatever happens next, so a replayed URL cannot be used twice
    // even if the exchange below fails.
    final verifier = _prefs.getString(_stateKey);
    await _prefs.remove(_stateKey);
    if (verifier == null || verifier.isEmpty) {
      throw const AuthFailure(
        'That sign-in link did not come from this device. Start sign-in '
        'again from the app.',
      );
    }

    // The exchange returns the session; nothing is installed until it does.
    // Assigning first meant a failed callback for account B left B's session
    // token beside A's cached JWT and user, and the next refresh quietly
    // switched accounts on a flow that had reported failure.
    final session = await _post('exchange', {
      'code': code,
      'verifier': verifier,
    });
    final user = await _apply(session, startedAt: generation);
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

    // Which session this refresh belongs to. Sign-out and sign-in both bump
    // it, so a slow response that lands after the account changed can be
    // recognised and dropped instead of resurrecting the old user or signing
    // the new one out.
    final generation = _generation;

    try {
      final session = await _post('refresh', {'session_token': sessionToken});
      // Null, not _accessToken: by now that field holds the *replacement*
      // account's token, and this caller asked on behalf of the previous one.
      // NeonStore pins a uid for its lifetime and fetches a token per
      // operation, so handing back the new account's token would run a query
      // for one account with another's credentials.
      if (generation != _generation) return null;
      final installed = await _install(session, startedAt: generation);
      // Checked again: _install awaits _save(), and another account can sign
      // in during that await. _accessToken would then hold the *new*
      // account's token, and returning it here would hand it to a caller that
      // asked on behalf of the old one.
      //
      // Against the generation this refresh installed, not the one it started
      // with: a refresh that brings back a changed display name or photo bumps
      // the generation itself, and comparing with the starting value threw
      // away credentials that were valid and already installed.
      if (installed.generation != _generation) return null;
      return _accessToken;
    } on AuthFailure catch (e) {
      if (generation != _generation) return null;

      if (!e.sessionRejected) {
        // A dropped connection is not a logout. Keep the session: the caller
        // sees this attempt fail, and the next one -- once there is a network
        // again -- can still refresh. Clearing here meant one lost packet
        // during an ordinary file upload ended the session with no way back.
        debugPrint('Token refresh failed, keeping session: $e');
        // A still-valid cached token is better than nothing while offline.
        final expires = _expiresAt;
        if (_accessToken != null &&
            expires != null &&
            DateTime.now().isBefore(expires)) {
          return _accessToken;
        }
        return null;
      }

      debugPrint('Session rejected, signing out: $e');
      await signOut();
      return null;
    }
  }

  Future<void> signOut() async {
    final sessionToken = _sessionToken;
    _generation++;
    _sessionToken = null;
    _accessToken = null;
    _expiresAt = null;
    _user = null;
    // Announced before anything is awaited, in the same synchronous step that
    // cleared the state. Emitting after the awaits let a sign-in that landed
    // in between announce its user first, and this stale null then told the
    // sync engine nobody was signed in while that user's credentials were
    // live.
    _users.add(null);
    // Both removals start here, before the first await: SharedPreferences
    // drops a key from its cache synchronously, so a sign-in that lands
    // while the platform write is pending can no longer find the old
    // session -- or the old PKCE verifier -- and pick it back up.
    final cleared = Future.wait([
      _prefs.remove(persistKey),
      _prefs.remove(_stateKey),
    ]);
    await cleared;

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
      // Not a rejection: the request never reached anyone who could reject it.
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
        // Only an explicit rejection means the session is gone. A 500 or a
        // 502 is the Worker having a bad minute, and treating that as
        // "signed out" is how a blip becomes a logout.
        sessionRejected: response.statusCode == 401 || response.statusCode == 403,
      );
    }
    return decoded;
  }

  static bool _sameAccount(AppUser? a, AppUser? b) {
    if (a == null || b == null) return a == b;
    return a.uid == b.uid &&
        a.email == b.email &&
        a.displayName == b.displayName &&
        a.photoUrl == b.photoUrl;
  }

  /// Installs a session response.
  ///
  /// Everything is parsed and checked *before* any field is written. The
  /// first version assigned as it went, so a response that was fine until its
  /// malformed `user` left the previous account holding the new account's
  /// tokens — a half-applied session that nothing afterwards could detect.
  ///
  /// [startedAt] is the generation the caller observed before its request.
  /// If the account has changed since — a sign-out, or another sign-in that
  /// finished first — the response is discarded rather than reinstating a
  /// session the user has already left.
  Future<AppUser> _apply(
    Map<String, dynamic> session, {
    int? startedAt,
  }) async {
    final installed = await _install(session, startedAt: startedAt);
    // Re-checked after the `_save()` await inside [_install]: a sign-out or
    // another sign-in in that window has replaced this session, and
    // returning its user would tell the caller it is signed in as someone
    // [currentUser] no longer is.
    if (installed.generation != _generation) {
      throw const AuthFailure('That sign-in was superseded.');
    }
    return installed.user;
  }

  /// [_apply], also reporting the generation as it stood right after this
  /// call committed -- before the `_save()` await, during which another
  /// session can replace this one.
  Future<({AppUser user, int generation})> _install(
    Map<String, dynamic> session, {
    int? startedAt,
  }) async {
    if (startedAt != null && startedAt != _generation) {
      throw const AuthFailure('That sign-in was superseded.');
    }

    final access = session['access_token'] as String?;
    if (access == null || access.isEmpty) {
      throw const AuthFailure('Sign-in did not return a session.');
    }

    final raw = session['user'];
    final user = raw is Map ? _toUser(raw.cast<String, dynamic>()) : null;
    if (user == null || user.uid.isEmpty) {
      throw const AuthFailure('Sign-in did not return an account.');
    }

    final expiresAt = (session['expires_at'] as num?)?.toInt();
    final expires = expiresAt != null
        ? DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000)
        : DateTime.now().add(const Duration(minutes: 5));

    // ---- commit ----
    final previous = _user;
    final previousToken = _sessionToken;
    final nextToken = session['session_token'] as String?;
    _accessToken = access;
    _sessionToken = nextToken ?? _sessionToken;
    _expiresAt = expires;
    _user = user;
    // A new account is now installed, so anything still in flight for the old
    // one is stale from here on. So is anything in flight for the old
    // *session* of the same account: signing in again as the same user
    // replaces the session token, and a refresh still holding the old one
    // would otherwise reinstall it over the new session. Not announced --
    // the account listeners care about has not changed.
    final sessionReplaced = previousToken != null &&
        nextToken != null &&
        nextToken != previousToken;
    if (!_sameAccount(previous, user) || sessionReplaced) _generation++;
    final installed = _generation;

    if (_persist) await _save();
    // Only announce an *account* change. Every refresh builds a fresh AppUser
    // with the same uid and profile, and emitting that tore down the sync
    // engine, built a new one and fired another heartbeat -- once an hour per
    // device, for nothing. Credentials are already updated above.
    // Only if nothing superseded this install while _save() was awaited. A
    // sign-out in that window has already announced null, and emitting the
    // user now would leave listeners -- the sync engine picks its account
    // from these -- on an account that currentUser says is gone.
    if (!_sameAccount(previous, user) && installed == _generation) {
      _users.add(user);
    }
    return (user: user, generation: installed);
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
