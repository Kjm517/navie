import 'package:flutter/material.dart';

import '../../app/design.dart';
import '../settings/bug_report_sheet.dart';

/// Help for someone who cannot get past the sign-in screen.
///
/// Self-serve comes first: the four fixes below cover nearly every sign-in
/// failure we have actually seen, and a fix now beats a reply later. What is
/// left goes to [BugReportSheet], the same form as everywhere else in the app
/// — signed out it posts to the Worker's unauthenticated sign-in report route,
/// so the report still reaches the admin Bug reports console.
class SignInHelpSheet extends StatelessWidget {
  const SignInHelpSheet({super.key, this.initialEmail});

  /// Whatever they had typed on the sign-in screen, so they do not retype it.
  final String? initialEmail;

  static Future<void> show(BuildContext context, {String? initialEmail}) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => SignInHelpSheet(initialEmail: initialEmail),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Trouble signing in?',
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontSize: 19),
                ),
                const SizedBox(height: 4),
                Text(
                  'Most sign-in problems are one of these.',
                  style: TextStyle(fontSize: 13.5, color: t.textMuted),
                ),
                const SizedBox(height: 18),
                const _Tip(
                  icon: Icons.wifi_off_rounded,
                  title: '“Network error. Check your connection.”',
                  body: 'Your connection reached us but could not look up the '
                      'server. Try mobile data instead of Wi-Fi — if that works, '
                      'the Wi-Fi network’s DNS is the problem. Setting the '
                      'device’s DNS to 1.1.1.1 fixes it.',
                ),
                const _Tip(
                  icon: Icons.password_rounded,
                  title: '“Wrong email or password.”',
                  body: 'Use “Forgot password?” above to set a new one. If you '
                      'first joined with Google, use “Continue with Google” — '
                      'that account has no password.',
                ),
                const _Tip(
                  icon: Icons.mark_email_unread_outlined,
                  title: 'No confirmation email',
                  body: 'Check spam. The message can take a few minutes. Make '
                      'sure the address has no typo — a wrong address is the '
                      'usual cause.',
                ),
                const _Tip(
                  icon: Icons.person_search_rounded,
                  title: 'Google sign-in does nothing',
                  body: 'A blocked pop-up is the usual cause on the web. Allow '
                      'pop-ups for this site, or sign in with an email address '
                      'and password instead.',
                ),
                const SizedBox(height: 8),
                Text('Still stuck?', style: AppTokens.sectionLabel(t.textMuted)),
                const SizedBox(height: 8),
                Text(
                  'Send this straight to us — no sign-in needed. Tell us what '
                  'happens and the exact message you see.',
                  style: TextStyle(fontSize: 13.5, color: t.textSecondary),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () {
                      // Replace this sheet rather than stacking a second one
                      // on top of it: two modal sheets deep on a phone leaves
                      // no room for the keyboard. The navigator's own context
                      // is used to open the next one, because this sheet's
                      // context is gone the moment it pops.
                      final navigator = Navigator.of(context);
                      navigator.pop();
                      BugReportSheet.show(
                        navigator.context,
                        initialEmail: initialEmail,
                      );
                    },
                    icon: const Icon(Icons.bug_report_outlined, size: 18),
                    label: const Text('Report a problem'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'We only receive what you type in the form, plus which '
                  'platform you are on.',
                  style: TextStyle(fontSize: 11.5, color: t.textFaint),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Tip extends StatelessWidget {
  const _Tip({required this.icon, required this.title, required this.body});

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: t.fill,
              borderRadius: BorderRadius.circular(Radii.inner),
            ),
            child: Icon(icon, size: 18, color: t.textSecondary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  body,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: t.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
