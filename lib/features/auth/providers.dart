import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/neon_bootstrap.dart';
import '../../app/providers.dart';
import 'data/auth_repository.dart';

/// Null when Neon isn't configured, so the UI can say so instead of throwing
/// when someone taps "Sign in".
final authRepositoryProvider = Provider<AuthRepository?>((ref) {
  if (!neonReady) return null;
  final repo = AuthRepository.withPrefs(ref.watch(sharedPrefsProvider));

  // A few features reach for a bearer token without a provider in hand
  // (file_sync, user_telemetry, paymongo_billing), as they did under
  // Supabase. Point that global at this session.
  // One tear-off, kept, so disposal can tell whether it still owns the
  // registration: two tear-offs of the same method are equal but not
  // identical.
  final supplier = repo.idToken;
  registerAccessTokenSupplier(supplier);

  ref.onDispose(() {
    unregisterAccessTokenSupplier(supplier);
    repo.dispose();
  });
  return repo;
});

/// The signed-in user, or null. Stays null in local-only mode.
final authStateProvider = StreamProvider<AppUser?>((ref) {
  final repo = ref.watch(authRepositoryProvider);
  if (repo == null) return Stream.value(null);
  return repo.authStateChanges();
});

/// Convenience: is someone signed in right now?
final isSignedInProvider = Provider<bool>((ref) {
  return ref.watch(authStateProvider).asData?.value != null;
});

/// Preference key for "keep me signed in". Read directly in `main` too, before
/// any provider exists, to end a session the user asked not to keep.
const keepSignedInKey = 'keep_signed_in';

/// Whether a session should outlive closing the app. Defaults to on.
final keepSignedInProvider =
    NotifierProvider<KeepSignedInController, bool>(KeepSignedInController.new);

class KeepSignedInController extends Notifier<bool> {
  @override
  bool build() =>
      ref.watch(sharedPrefsProvider).getBool(keepSignedInKey) ?? true;

  Future<void> set(bool value) async {
    state = value;
    await ref.read(sharedPrefsProvider).setBool(keepSignedInKey, value);
  }
}
