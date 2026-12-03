import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:notably/features/admin/admin_neon.dart';
import 'package:notably/features/auth/data/neon_auth_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The staff session must be a thing of its own.
///
/// Under Supabase it was a second `SupabaseClient` with its own persist key,
/// which looked separate and was not: gotrue joins a web BroadcastChannel
/// named after the project URL, so both clients shared one channel and signing
/// in as staff logged the note-taking app in as staff too.
///
/// The Neon build has no client to share anything — [NeonAuthSession] is plain
/// HTTP against the Worker's `/auth/*` proxy with its own preferences key. The
/// behaviours below are the ones that mattered then and still matter now, so
/// they are pinned against the new protocol rather than retired with the bug.
const String kAppSessionKey = 'notably_session';

Map<String, Object?> _session({
  required String accessToken,
  String sessionToken = 'session-1',
  int expiresInSeconds = 3600,
  String email = 'admin@example.com',
}) {
  return {
    'access_token': accessToken,
    'session_token': sessionToken,
    'expires_at': DateTime.now()
            .add(Duration(seconds: expiresInSeconds))
            .millisecondsSinceEpoch ~/
        1000,
    'user': {
      'id': 'uid-1',
      'email': email,
      'name': 'Staff One',
    },
  };
}

Future<AdminAuth> _auth(MockClient client) async {
  final auth = NeonAuthSession(
    endpoint: 'https://notably-files.example.workers.dev',
    prefs: await SharedPreferences.getInstance(),
    persistKey: kAdminPersistSessionKey,
    client: client,
  );
  await auth.restore();
  return auth;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('signing in stores the staff session under its own key', () async {
    late Uri called;
    final auth = await _auth(MockClient((request) async {
      called = request.url;
      return http.Response(jsonEncode(_session(accessToken: 'access-1')), 200);
    }));

    await auth.signInWithEmail('admin@example.com', 'hunter2');

    expect(called.path, '/auth/sign-in');
    expect(auth.currentUser?.email, 'admin@example.com');
    expect(auth.currentUser?.displayName, 'Staff One');
    expect(await auth.accessToken(), 'access-1');

    final prefs = await SharedPreferences.getInstance();
    // Its own key, and — just as importantly — nothing under the app's.
    expect(prefs.getString(kAdminPersistSessionKey), isNotNull);
    expect(prefs.getString(kAppSessionKey), isNull);
  });

  test('a restored session survives a restart', () async {
    final auth = await _auth(MockClient((_) async =>
        http.Response(jsonEncode(_session(accessToken: 'access-1')), 200)));
    await auth.signInWithEmail('admin@example.com', 'hunter2');

    // A second instance over the same preferences, as a page reload would be.
    final reopened = await _auth(MockClient((_) async {
      throw StateError('restore must not need the network');
    }));
    await reopened.restore();

    expect(reopened.currentUser?.uid, 'uid-1');
  });

  test('the stored session is readable before anyone subscribes', () async {
    final auth = await _auth(MockClient((_) async =>
        http.Response(jsonEncode(_session(accessToken: 'access-1')), 200)));
    await auth.signInWithEmail('admin@example.com', 'hunter2');

    // Construct and immediately listen, without awaiting restore. The stream
    // has to wait for the disk read rather than emitting a premature null —
    // otherwise a cold start shows the console signed out until a hot reload.
    final reopened = NeonAuthSession(
      endpoint: 'https://notably-files.example.workers.dev',
      prefs: await SharedPreferences.getInstance(),
      persistKey: kAdminPersistSessionKey,
      client: MockClient((_) async => http.Response('{}', 500)),
    );

    expect(await reopened.authStateChanges().first, isNotNull);
  });

  test('an expired token is refreshed before it is handed out', () async {
    final paths = <String>[];
    final auth = await _auth(MockClient((request) async {
      paths.add(request.url.path);
      if (request.url.path.endsWith('/sign-in')) {
        // Already expired, so the very next read has to refresh.
        return http.Response(
          jsonEncode(
            _session(accessToken: 'stale', expiresInSeconds: -10),
          ),
          200,
        );
      }
      return http.Response(jsonEncode(_session(accessToken: 'fresh')), 200);
    }));

    await auth.signInWithEmail('admin@example.com', 'hunter2');
    expect(await auth.accessToken(), 'fresh');
    expect(paths.last, '/auth/refresh');
  });

  test('a token inside the refresh skew is treated as spent', () async {
    final paths = <String>[];
    final auth = await _auth(MockClient((request) async {
      paths.add(request.url.path);
      if (request.url.path.endsWith('/sign-in')) {
        // Valid, but expiring inside the 60s skew — a slow request started
        // with it would die mid-flight.
        return http.Response(
          jsonEncode(_session(accessToken: 'nearly', expiresInSeconds: 20)),
          200,
        );
      }
      return http.Response(jsonEncode(_session(accessToken: 'fresh')), 200);
    }));

    await auth.signInWithEmail('admin@example.com', 'hunter2');
    expect(await auth.accessToken(), 'fresh');
    expect(paths.last, '/auth/refresh');
  });

  test('a rejected refresh ends the session instead of looping', () async {
    var refreshes = 0;
    final auth = await _auth(MockClient((request) async {
      if (request.url.path.endsWith('/sign-in')) {
        return http.Response(
          jsonEncode(_session(accessToken: 'stale', expiresInSeconds: -10)),
          200,
        );
      }
      if (request.url.path.endsWith('/refresh')) refreshes++;
      return http.Response('{"error":"Session is no longer valid."}', 401);
    }));

    await auth.signInWithEmail('admin@example.com', 'hunter2');

    expect(await auth.accessToken(), isNull);
    expect(auth.currentUser, isNull);
    expect(refreshes, 1, reason: 'must not retry a dead session');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(kAdminPersistSessionKey), isNull);
  });

  test('bad credentials report something a person can act on', () async {
    final auth = await _auth(MockClient((_) async => http.Response(
          '{"error":"Wrong email or password."}',
          401,
        )));

    await expectLater(
      auth.signInWithEmail('admin@example.com', 'wrong'),
      throwsA(
        isA<Exception>().having(
          (e) => '$e',
          'message',
          contains('Wrong email or password'),
        ),
      ),
    );
    expect(auth.currentUser, isNull);
  });

  test('a network failure is reported as one, not as bad credentials', () async {
    final auth = await _auth(MockClient((_) async {
      throw http.ClientException('connection closed');
    }));

    await expectLater(
      auth.signInWithEmail('admin@example.com', 'hunter2'),
      throwsA(
        isA<Exception>().having(
          (e) => '$e',
          'message',
          contains('Network error'),
        ),
      ),
    );
  });

  test('signing out of staff clears only the staff session', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kAppSessionKey, 'the-app-session');

    final auth = await _auth(MockClient((_) async =>
        http.Response(jsonEncode(_session(accessToken: 'access-1')), 200)));
    await auth.signInWithEmail('admin@example.com', 'hunter2');
    await auth.signOut();

    expect(auth.currentUser, isNull);
    expect(prefs.getString(kAdminPersistSessionKey), isNull);
    // The whole point: the app's session is untouched by staff sign-out.
    expect(prefs.getString(kAppSessionKey), 'the-app-session');
  });

  test('sign-out clears local state even when the Worker call fails', () async {
    final auth = await _auth(MockClient((request) async {
      if (request.url.path.endsWith('/sign-out')) {
        return http.Response('{"error":"boom"}', 500);
      }
      return http.Response(jsonEncode(_session(accessToken: 'access-1')), 200);
    }));
    await auth.signInWithEmail('admin@example.com', 'hunter2');

    // Must not throw: leaving the console looking signed in is worse than a
    // server-side session that expires on its own.
    await auth.signOut();

    expect(auth.currentUser, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(kAdminPersistSessionKey), isNull);
  });

  test('"keep me signed in" off keeps the session out of storage', () async {
    final auth = await _auth(MockClient((_) async =>
        http.Response(jsonEncode(_session(accessToken: 'access-1')), 200)));

    await auth.applyPersistence(keepSignedIn: false);
    await auth.signInWithEmail('admin@example.com', 'hunter2');

    // Signed in and usable right now...
    expect(auth.currentUser?.uid, 'uid-1');
    expect(await auth.accessToken(), 'access-1');

    // ...but nothing on disk to resume from. The Supabase SDK could not do
    // this on mobile, which is why main.dart used to sign the user out on
    // cold start to fake it.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(kAdminPersistSessionKey), isNull);
  });
}
