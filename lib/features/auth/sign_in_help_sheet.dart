import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/design.dart';
import '../../core/sync/user_telemetry.dart';

/// Help for someone who cannot get past the sign-in screen.
///
/// The ordinary bug reporter cannot serve these people: it stamps the report
/// with the signed-in user and posts to a route that requires a token, and
/// anyone locked out has neither. So this offers the same kind of form,
/// against `POST /user/sign-in-report` — the one unauthenticated write in the
/// Worker — and the report lands in the same admin Bug reports console.
///
/// Self-serve comes first regardless: the four fixes below cover nearly every
/// sign-in failure we have actually seen, and a fix now beats a reply later.
class SignInHelpSheet extends StatefulWidget {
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
  State<SignInHelpSheet> createState() => _SignInHelpSheetState();
}

class _SignInHelpSheetState extends State<SignInHelpSheet> {
  late final _email = TextEditingController(text: widget.initialEmail ?? '');
  final _description = TextEditingController();
  var _busy = false;

  @override
  void dispose() {
    _email.dispose();
    _description.dispose();
    super.dispose();
  }

  /// Nearly every sign-in report comes down to the device or the network, and
  /// asking afterwards costs a round trip with someone already frustrated.
  String get _deviceLabel {
    if (kIsWeb) return 'Web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.fuchsia => 'Fuchsia',
    };
  }

  Future<void> _send() async {
    final description = _description.text.trim();
    if (description.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please describe what happens when you try to sign in.'),
        ),
      );
      return;
    }

    setState(() => _busy = true);
    final result = await UserTelemetry.submitSignInReport(
      description: description,
      device: _deviceLabel,
      email: _email.text,
    );
    if (!mounted) return;
    setState(() => _busy = false);

    if (result.ok) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Report sent. We will look into it and get you in.'),
        ),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.error ?? 'Could not send the report.')),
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
                TextField(
                  controller: _email,
                  enabled: !_busy,
                  keyboardType: TextInputType.emailAddress,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'Your email',
                    hintText: 'So we can reply',
                  ),
                  textInputAction: TextInputAction.next,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _description,
                  enabled: !_busy,
                  minLines: 3,
                  maxLines: 6,
                  maxLength: 4000,
                  decoration: const InputDecoration(
                    labelText: 'What happens?',
                    hintText: 'The exact message, and what you tried',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 4),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _send,
                    icon: _busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_rounded, size: 18),
                    label: Text(_busy ? 'Sending…' : 'Send report'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'We only receive what you type here, plus your platform '
                  '($_deviceLabel).',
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
