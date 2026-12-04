import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/admin/admin_console_gate.dart';
import '../features/admin/admin_section.dart';
import '../features/auth/data/auth_repository.dart';
import '../features/auth/providers.dart';
import '../features/auth/sign_in_screen.dart';
import '../features/editor/editor_screen.dart';
import '../features/flashcards/flashcard_deck_page.dart';
import '../features/flashcards/flashcard_decks_page.dart';
import '../features/library/library_screen.dart';
import '../features/library/trash_screen.dart';
import '../features/settings/billing_history_screen.dart';
import '../features/settings/global_quiz_history_page.dart';
import '../features/settings/settings_screen.dart';
import 'admin_route.dart';
import 'neon_bootstrap.dart';
import 'page_routes.dart';

/// Top-level app routing, including the auth gate that keeps an
/// unauthenticated user on the sign-in screen when Supabase is configured.
///
/// Admin routes (`/admin/...`) bypass the main sign-in gate so
/// [AdminConsoleGate] can show the staff sign-in screen instead.
final routerProvider = Provider<GoRouter>((ref) {
  final user = ValueNotifier<AppUser?>(
    ref.read(authStateProvider).asData?.value,
  );
  ref.onDispose(user.dispose);

  ref.listen<AsyncValue<AppUser?>>(authStateProvider, (_, next) {
    user.value = next.asData?.value;
  });

  return GoRouter(
    initialLocation: '/',
    refreshListenable: user,
    redirect: (context, state) {
      if (!neonReady) return null;

      final loc = state.matchedLocation;
      final signedIn = user.value != null;
      final admin = isAdminRoute(state);

      if (!signedIn) {
        if (admin) return null;
        // Keep Google's callback on the URL so the sign-in screen can redeem
        // it. Redirecting to bare /sign-in dropped it. The Worker returns the
        // code in the *fragment* (it never reaches a server log), so the
        // fragment is checked too, and the redirect keeps both query and
        // fragment rather than rebuilding the URL from the query alone.
        final fragment = _fragmentParams(state.uri);
        final oauth = state.uri.queryParameters.containsKey('code') ||
            state.uri.queryParameters.containsKey('error') ||
            fragment.containsKey('code') ||
            fragment.containsKey('error');
        if (oauth) {
          if (loc == '/sign-in') return null;
          return state.uri.replace(path: '/sign-in').toString();
        }
        return loc == '/sign-in' ? null : '/sign-in';
      }

      if (loc == '/sign-in') {
        final next = state.uri.queryParameters['next'];
        if (next != null && next.startsWith('/admin')) return next;
        return '/';
      }

      return null;
    },
    routes: [
      GoRoute(
        path: '/sign-in',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          fullscreenDialog: true,
          child: const SignInScreen(),
        ),
      ),
      GoRoute(
        path: '/',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const LibraryScreen(parentId: null),
        ),
      ),
      GoRoute(
        path: '/folder/:id',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: LibraryScreen(parentId: state.pathParameters['id']),
        ),
      ),
      GoRoute(
        path: '/doc/:id',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: EditorScreen(documentId: state.pathParameters['id']!),
        ),
      ),
      GoRoute(
        path: '/trash',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const TrashScreen(),
        ),
      ),
      GoRoute(
        path: '/settings',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const SettingsScreen(),
        ),
      ),
      GoRoute(
        path: '/quiz-history',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const GlobalQuizHistoryPage(),
        ),
      ),
      GoRoute(
        path: '/flashcards',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const FlashcardDecksPage(),
        ),
        routes: [
          GoRoute(
            path: ':deckId',
            pageBuilder: (context, state) => notablyPage(
              key: state.pageKey,
              child: FlashcardDeckPage(
                deckId: state.pathParameters['deckId']!,
              ),
            ),
          ),
        ],
      ),
      GoRoute(
        path: '/billing-history',
        pageBuilder: (context, state) => notablyPage(
          key: state.pageKey,
          child: const BillingHistoryScreen(),
        ),
      ),
      GoRoute(
        path: '/admin',
        redirect: (context, state) => AdminSection.overview.location,
      ),
      for (final section in AdminSection.values)
        GoRoute(
          path: section.location,
          pageBuilder: (context, state) => notablyPage(
            key: state.pageKey,
            child: AdminConsoleGate(section: section),
          ),
        ),
    ],
    errorBuilder: (context, state) {
      // Deep-link `/admin` variants that missed a child segment.
      if (isAdminRoute(state)) {
        return AdminConsoleGate(section: AdminSection.overview);
      }
      return Scaffold(
        body: Center(child: Text('Route error: ${state.error}')),
      );
    },
  );
});

/// The fragment as key/value pairs, or empty when it is not a query string
/// (a hash-routed path, say) -- which is never an OAuth callback.
Map<String, String> _fragmentParams(Uri uri) {
  if (uri.fragment.isEmpty) return const {};
  try {
    return Uri.splitQueryString(uri.fragment);
  } on FormatException {
    return const {};
  }
}
