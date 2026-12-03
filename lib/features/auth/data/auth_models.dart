/// The shapes the rest of the app knows auth by.
///
/// Split out of `auth_repository.dart` during the Neon migration so that
/// `NeonAuthSession` can use them without the repository importing the session
/// and the session importing the repository. `auth_repository.dart` re-exports
/// this file, so every existing `import '.../auth_repository.dart'` still
/// resolves `AppUser`, `AuthResult` and `AuthFailure` exactly as before.
library;

/// Result of a sign-in or sign-up attempt.
class AuthResult {
  const AuthResult({required this.user, this.isNewUser = false});

  final AppUser user;

  /// True when the account was just created (email sign-up or first OAuth).
  final bool isNewUser;
}

/// A signed-in user, reduced to what the app actually needs.
class AppUser {
  const AppUser({
    required this.uid,
    this.email,
    this.displayName,
    this.photoUrl,
  });

  final String uid;
  final String? email;
  final String? displayName;
  final String? photoUrl;

  /// Best label for the account menu.
  String get label =>
      displayName?.isNotEmpty == true ? displayName! : (email ?? 'Signed in');
}

/// Something went wrong signing in, with a message safe to show the user.
class AuthFailure implements Exception {
  const AuthFailure(this.message, {this.sessionRejected = false});

  final String message;

  /// True only when the server explicitly refused the session (401/403).
  ///
  /// The distinction decides whether the session is discarded or kept for a
  /// retry. A network error, a 500 and a rejected session all surfaced as the
  /// same failure before, so a dropped packet during an ordinary request
  /// logged the user out with no way back.
  final bool sessionRejected;

  @override
  String toString() => message;
}
