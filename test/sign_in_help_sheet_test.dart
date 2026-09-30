import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/app/theme.dart';
import 'package:notably/features/auth/sign_in_help_sheet.dart';
import 'package:notably/features/settings/bug_report_sheet.dart';

/// This sheet is the last resort for someone who cannot get in, so what is
/// worth locking down is that the self-serve fixes come first and that the way
/// out is the in-app report form — not an email address, which is where this
/// used to dead-end.
Widget _host(Widget child) => ProviderScope(
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(body: child),
      ),
    );

void main() {
  testWidgets('leads with the fixes that actually solve sign-in',
      (tester) async {
    await tester.pumpWidget(_host(const SignInHelpSheet()));
    await tester.pump();

    expect(find.text('Trouble signing in?'), findsOneWidget);
    expect(find.textContaining('DNS'), findsOneWidget);
  });

  testWidgets('sends people to the report form, not to email', (tester) async {
    await tester.pumpWidget(_host(const SignInHelpSheet()));
    await tester.pump();

    expect(find.text('Report a problem'), findsOneWidget);
    // The address behind the old button had no inbox, so it must not come back.
    expect(find.textContaining('@'), findsNothing);
    expect(find.textContaining('Email support'), findsNothing);
  });

  testWidgets('the form it opens works without an account', (tester) async {
    // authRepositoryProvider is null in a bare ProviderScope, so authState is
    // a signed-out stream — exactly the case this path exists for.
    await tester.pumpWidget(
      _host(const BugReportSheet(initialEmail: 'someone@example.com')),
    );
    await tester.pumpAndSettle();

    // Reply address carried over, and nothing that needs a token is offered.
    expect(find.text('someone@example.com'), findsOneWidget);
    expect(find.text('Send report'), findsOneWidget);
    expect(find.text('Attachments'), findsNothing);
    expect(find.text('Attach diagnostics'), findsNothing);
  });
}
