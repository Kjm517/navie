import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/app/theme.dart';
import 'package:notably/features/auth/sign_in_help_sheet.dart';

/// This sheet is the last resort for someone who cannot get in, so the things
/// worth locking down are that it never silently sends nothing, and that it
/// carries over the address they already typed instead of asking twice.
Widget _host(Widget child) => MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(body: child),
    );

void main() {
  testWidgets('offers the form as well as the self-serve fixes', (tester) async {
    await tester.pumpWidget(_host(const SignInHelpSheet()));
    await tester.pump();

    expect(find.text('Trouble signing in?'), findsOneWidget);
    expect(find.textContaining('DNS'), findsOneWidget);
    expect(find.text('Send report'), findsOneWidget);
  });

  testWidgets('carries over the address typed on the sign-in screen',
      (tester) async {
    await tester.pumpWidget(
      _host(const SignInHelpSheet(initialEmail: 'someone@example.com')),
    );
    await tester.pump();

    expect(find.text('someone@example.com'), findsOneWidget);
  });

  testWidgets('will not send an empty report', (tester) async {
    await tester.pumpWidget(_host(const SignInHelpSheet()));
    await tester.pump();

    await tester.ensureVisible(find.text('Send report'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send report'));
    await tester.pump();

    // No request is attempted, so nothing can hang: the sheet just asks for
    // the one thing it cannot do without.
    expect(
      find.textContaining('describe what happens'),
      findsOneWidget,
    );
    expect(find.text('Sending…'), findsNothing);
  });
}
