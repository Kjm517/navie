import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/design.dart';
import '../admin_access.dart';
import '../admin_api.dart';
import '../admin_auth_providers.dart';
import '../admin_dates.dart';
import '../csv_export.dart';
import '../widgets/admin_widgets.dart';

enum _UserType { free, monthly, yearly, lifetime }

bool _isLifetimeExpiry(String? iso) {
  if (iso == null || iso.isEmpty) return true;
  final parsed = DateTime.tryParse(iso);
  return parsed != null && parsed.year >= 2099;
}

_UserType _typeFromUser(AdminUserRow u) {
  if (!u.isPremium) return _UserType.free;
  if (u.plan == 'lifetime' || _isLifetimeExpiry(u.premiumExpiresAt)) {
    return _UserType.lifetime;
  }
  if (u.plan == 'yearly') return _UserType.yearly;
  return _UserType.monthly;
}

String _typeLabel(_UserType type) => switch (type) {
      _UserType.free => 'Free',
      _UserType.monthly => 'Monthly',
      _UserType.yearly => 'Yearly',
      _UserType.lifetime => 'Lifetime',
    };

String? _planApiValue(_UserType type) => switch (type) {
      _UserType.free => null,
      _UserType.monthly => 'monthly',
      _UserType.yearly => 'yearly',
      _UserType.lifetime => 'lifetime',
    };

String _formatDay(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Accounts whose deletion stopped halfway, kept until a retry finishes it.
///
/// The Worker removes the R2 user-index entry and then the identity before it
/// purges Postgres, so after a partial deletion the account is in no list the
/// console can fetch. This is the only place the retry target survives a
/// refresh, a new search, or leaving the Users page -- not page state, which
/// went with the page.
///
/// Keyed by the signed-in admin's uid. The provider outlives a sign-out, and
/// one global map showed the next operator on the same browser the accounts
/// -- emails included -- that the previous one had been deleting.
final _unfinishedDeletionsProvider =
    StateProvider.family<Map<String, AdminUserRow>, String>(
  (ref, adminUid) => const {},
);

/// The signed-in admin's uid, or null while signed out or loading -- in
/// which case there is no one to remember unfinished deletions for.
String? _adminUid(WidgetRef ref) =>
    ref.watch(adminAuthStateProvider).asData?.value?.uid;

class AdminUsersPage extends ConsumerStatefulWidget {
  const AdminUsersPage({super.key});

  @override
  ConsumerState<AdminUsersPage> createState() => _AdminUsersPageState();
}

class _AdminUsersPageState extends ConsumerState<AdminUsersPage> {
  final _search = TextEditingController();
  var _query = '';
  // Nullable so a hot-reload onto an already-mounted State does not leave
  // these as JS `undefined` (which then crashes on `.contains`).
  Set<String>? _busyUids;
  Set<String>? _deletingUids;

  Set<String> get _busy => _busyUids ??= <String>{};
  Set<String> get _deleting => _deletingUids ??= <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _invalidateUserLists() {
    ref.invalidate(adminUsersProvider(_query));
    ref.invalidate(adminUsersProvider(''));
    ref.invalidate(adminSubscriptionsProvider);
    ref.invalidate(adminOverviewProvider(30));
    ref.invalidate(adminBadgeCountsProvider);
  }

  Future<void> _setType(AdminUserRow user, _UserType type) async {
    final api = ref.read(adminApiServiceProvider);
    if (api == null) return;
    if (_typeFromUser(user) == type) return;

    setState(() => _busy.add(user.uid));
    try {
      await api.updateSubscription(
        user.uid,
        isPremium: type != _UserType.free,
        plan: _planApiValue(type),
      );
      _invalidateUserLists();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Set ${user.email ?? shortUid(user.uid)} → ${_typeLabel(type)}',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _busy.remove(user.uid));
    }
  }

  Future<void> _openEditor(AdminUserRow user) async {
    final outcome = await showModalBottomSheet<_EditorOutcome>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _UserEditorSheet(user: user),
    );
    if (!mounted) return;
    switch (outcome) {
      case _EditorOutcome.saved:
        _invalidateUserLists();
      case _EditorOutcome.deleteRequested:
        // The sheet used to delete on its own, ignore the result, and report
        // "changed" -- so a partial deletion refreshed the list and lost the
        // account. One path now handles all three outcomes.
        await _deleteUser(user);
      case null:
        break;
    }
  }

  /// Takes the notifier rather than reading `ref`: a deletion can finish after
  /// the operator has left the page, and `ref` throws once this State is
  /// disposed -- which is exactly when the record matters most.
  static void _setUnfinished(
    StateController<Map<String, AdminUserRow>> notifier,
    AdminUserRow user, {
    required bool unfinished,
  }) {
    final next = {...notifier.state};
    if (unfinished) {
      next[user.uid] = user;
    } else {
      next.remove(user.uid);
    }
    notifier.state = next;
  }

  Future<void> _deleteUser(AdminUserRow user) async {
    final api = ref.read(adminApiServiceProvider);
    if (api == null) return;
    final label = user.email ?? shortUid(user.uid);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete $label?'),
        content: const Text(
          // "Attempted", not "deleted": it needs NEON_API_KEY,
          // NEON_PROJECT_ID and NEON_BRANCH_ID all set, and naming only the
          // first promised an outcome the Worker could not deliver.
          'Removes their files from R2 and their notes from the database, '
          'and attempts to delete their login (the Worker needs '
          'NEON_API_KEY, NEON_PROJECT_ID and NEON_BRANCH_ID). You will be '
          'told if any part does not finish. This cannot be undone.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final adminUid = ref.read(adminAuthStateProvider).asData?.value?.uid;
    final unfinishedDeletions = adminUid == null
        ? null
        : ref.read(_unfinishedDeletionsProvider(adminUid).notifier);
    // Known to be half-deleted before this attempt: from an earlier attempt
    // in this session, or the Worker's durable marker.
    final wasUnfinished = user.pendingPurge ||
        (unfinishedDeletions?.state.containsKey(user.uid) ?? false);
    setState(() => _deleting.add(user.uid));
    try {
      final result = await api.deleteUser(user.uid);
      // Only on a clean deletion. The Worker removes the R2 user-index entry
      // before it touches the identity, so refetching after a half-done
      // delete drops the row from the list entirely — and the operator told
      // to "delete again to finish" has nothing left to click.
      if (result.authDeleted && mounted) _invalidateUserLists();
      // Only a partial deletion is worth remembering: the login is gone, so
      // no list will bring the account back. "Files deleted, login kept"
      // still has a login, and searches still find it.
      // Kept until a retry actually finishes. A retry whose identity call
      // errors reports identityDeleted=false, and keying on that alone
      // dropped an account whose rows were still in Postgres.
      if (unfinishedDeletions != null) {
        _setUnfinished(
          unfinishedDeletions,
          user,
          unfinished:
              !result.authDeleted && (result.identityDeleted || wasUnfinished),
        );
      }
      if (mounted) {
        // Three outcomes, not two. The middle one — login gone, rows left
        // behind — used to read as "Login was not deleted", which sent the
        // operator looking in exactly the wrong place.
        final String message;
        if (result.authDeleted) {
          // Login and data are gone; the last sweep of their files runs on
          // the Worker's hourly schedule, after any upload already in flight
          // can have landed. Said so, rather than implied to be instant.
          message = 'Deleted $label. A final sweep of their files runs '
              'within the next two hours.';
        } else if (result.identityDeleted) {
          message = 'Partly deleted $label: the login is gone, but their '
              'data could not be cleared. Delete again to finish.';
        } else if (wasUnfinished) {
          // A retry of a deletion that had already removed the login. Its
          // identity call failing says nothing about a login that is gone;
          // "the login was not deleted" sent the operator after the wrong
          // half. What is true is that cleanup has still not finished.
          final reason = result.authError;
          message = 'Cleanup for $label is still incomplete'
              '${reason == null || reason.isEmpty ? '' : ': $reason'}. '
              'Delete again to retry.';
        } else {
          message = 'Deleted $label\u2019s files. The login was not deleted.';
        }

        // An incomplete deletion has to stay on screen, and stay clickable.
        if (!result.authDeleted) {
          setState(() => _deleting.remove(user.uid));
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(message)),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _deleting.remove(user.uid));
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final usersAsync = ref.watch(adminUsersProvider(_query));
    final canWrite = ref.watch(adminCanWriteProvider);
    final adminUid = _adminUid(ref);
    final unfinished = adminUid == null
        ? const <String, AdminUserRow>{}
        : ref.watch(_unfinishedDeletionsProvider(adminUid));

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AdminPageHeader(
            title: 'Users',
            subtitle:
                'Edit a user for name, membership, and expiry — or tap the type chip for a quick plan change.',
            trailing: usersAsync.asData == null
                ? null
                : OutlinedButton.icon(
                    onPressed: () async {
                      final rows = usersAsync.asData!.value;
                      await exportCsv(
                        filename: 'notably-users.csv',
                        headers: const [
                          'uid',
                          'email',
                          'name',
                          'plan',
                          'storage_bytes',
                          'last_seen',
                        ],
                        rows: [
                          for (final u in rows)
                            [
                              u.uid,
                              u.email ?? '',
                              u.displayName ?? '',
                              u.isPremium ? (u.plan ?? 'premium') : 'free',
                              '${u.storageBytes}',
                              u.lastSeenAt ?? '',
                            ],
                        ],
                      );
                    },
                    icon: const Icon(Icons.download_outlined, size: 18),
                    label: const Text('CSV'),
                  ),
          ),
          const SizedBox(height: 16),
          AdminSearchField(
            controller: _search,
            hint: 'Search Auth email, name, or UID',
            onChanged: (v) => setState(() => _query = v.trim()),
          ),
          const SizedBox(height: 16),
          usersAsync.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => AdminErrorView(
              message: '$e',
              onRetry: () => ref.invalidate(adminUsersProvider(_query)),
            ),
            data: (users) {
              final fetched = {for (final u in users) u.uid};
              final needle = _query.toLowerCase();
              final visible = [
                // Unfinished deletions first, and whatever the fetched list
                // says: they are in no list the Worker can return any more.
                for (final u in unfinished.values)
                  if (!fetched.contains(u.uid) &&
                      !_deleting.contains(u.uid) &&
                      (needle.isEmpty ||
                          u.uid.toLowerCase().contains(needle) ||
                          (u.email ?? '').toLowerCase().contains(needle) ||
                          (u.displayName ?? '').toLowerCase().contains(needle)))
                    u,
                for (final u in users)
                  if (!_deleting.contains(u.uid)) u,
              ];
              return AdminDataTable(
                columns: const ['Account', 'Storage', 'User type', 'Last seen', ''],
                flex: const [5, 2, 2, 2],
                actionWidth: 96,
                emptyMessage:
                    'No users yet — open the app signed in to register a heartbeat.',
                rows: [
                  for (final u in visible)
                    [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            u.email ?? u.displayName ?? shortUid(u.uid),
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: t.text,
                            ),
                          ),
                          if (u.displayName != null &&
                              u.displayName!.isNotEmpty &&
                              u.email != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              u.displayName!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: t.textMuted),
                            ),
                          ],
                          Text(
                            shortUid(u.uid),
                            style: AppTokens.mono(size: 10, color: t.textFaint),
                          ),
                          if (u.pendingPurge || unfinished.containsKey(u.uid))
                            Text(
                              'Deletion unfinished \u2014 delete again',
                              style: TextStyle(fontSize: 11, color: t.pdfBadge),
                            ),
                        ],
                      ),
                      Text(
                        formatStorageBytes(u.storageBytes),
                        style: TextStyle(color: t.textSecondary),
                      ),
                      _UserTypeMenu(
                        current: _typeFromUser(u),
                        busy: _busy.contains(u.uid),
                        onSelected: canWrite ? (type) => _setType(u, type) : null,
                      ),
                      Text(
                        formatAdminWhen(u.lastSeenAt),
                        style: AppTokens.mono(size: 11, color: t.textMuted),
                      ),
                      if (canWrite)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Edit user',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                              icon: const Icon(Icons.edit_outlined, size: 20),
                              onPressed: () => _openEditor(u),
                            ),
                            IconButton(
                              tooltip: 'Delete user',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                              icon: Icon(Icons.delete_outline, size: 20, color: t.pdfBadge),
                              onPressed: () => _deleteUser(u),
                            ),
                          ],
                        )
                      else
                        const SizedBox.shrink(),
                    ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _UserTypeMenu extends StatelessWidget {
  const _UserTypeMenu({
    required this.current,
    required this.onSelected,
    this.busy = false,
  });

  final _UserType current;
  final ValueChanged<_UserType>? onSelected;
  final bool busy;

  Color _color(AppTokens t) => switch (current) {
        _UserType.free => t.textMuted,
        _UserType.monthly => t.success,
        _UserType.yearly => t.accentText,
        _UserType.lifetime => t.premiumText,
      };

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return IgnorePointer(
      ignoring: busy || onSelected == null,
      child: Opacity(
        opacity: busy ? 0.45 : 1,
        child: PopupMenuButton<_UserType>(
      tooltip: 'Change user type',
      initialValue: current,
      onSelected: onSelected,
      itemBuilder: (context) => [
        for (final type in _UserType.values)
          PopupMenuItem(
            value: type,
            child: Row(
              children: [
                Icon(
                  type == current ? Icons.check_rounded : Icons.circle_outlined,
                  size: 16,
                  color: type == current ? t.accentText : t.textFaint,
                ),
                const SizedBox(width: 10),
                Text(_typeLabel(type)),
              ],
            ),
          ),
      ],
      child: AdminStatusChip(
        label: _typeLabel(current),
        color: _color(t),
      ),
        ),
      ),
    );
  }
}

/// What the editor sheet asks of the page when it closes.
enum _EditorOutcome { saved, deleteRequested }

class _UserEditorSheet extends ConsumerStatefulWidget {
  const _UserEditorSheet({required this.user});

  final AdminUserRow user;

  @override
  ConsumerState<_UserEditorSheet> createState() => _UserEditorSheetState();
}

class _UserEditorSheetState extends ConsumerState<_UserEditorSheet> {
  late final TextEditingController _name;
  late final TextEditingController _email;
  late _UserType _type;
  DateTime? _expiresAt;
  var _saving = false;

  @override
  void initState() {
    super.initState();
    final u = widget.user;
    _name = TextEditingController(text: u.displayName ?? '');
    _email = TextEditingController(text: u.email ?? '');
    _type = _typeFromUser(u);
    if (u.premiumExpiresAt != null) {
      final parsed = DateTime.tryParse(u.premiumExpiresAt!)?.toLocal();
      if (parsed != null && parsed.year < 9000) {
        _expiresAt = parsed;
      }
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _email.dispose();
    super.dispose();
  }

  Future<void> _pickExpiry() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _expiresAt ?? now.add(const Duration(days: 30)),
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(now.year + 10),
    );
    if (picked != null) setState(() => _expiresAt = picked);
  }

  Future<void> _save() async {
    final api = ref.read(adminApiServiceProvider);
    if (api == null) return;
    if (_type != _UserType.free &&
        _type != _UserType.lifetime &&
        _expiresAt == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pick a membership expiry date.')),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final expiryIso = _type == _UserType.free ||
              _type == _UserType.lifetime ||
              _expiresAt == null
          ? null
          : DateTime(
              _expiresAt!.year,
              _expiresAt!.month,
              _expiresAt!.day,
              23,
              59,
              59,
            ).toUtc().toIso8601String();
      await api.updateUser(
        widget.user.uid,
        email: _email.text.trim(),
        displayName: _name.text.trim(),
        isPremium: _type != _UserType.free,
        plan: _planApiValue(_type),
        expiresAt: expiryIso,
      );
      if (mounted) Navigator.pop(context, _EditorOutcome.saved);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    final busy = _saving;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + bottom),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Edit user',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: t.text),
            ),
            const SizedBox(height: 4),
            Text(
              shortUid(widget.user.uid),
              style: AppTokens.mono(size: 11, color: t.textFaint),
            ),
            const SizedBox(height: 16),
            Text('Display name', style: AppTokens.sectionLabel(t.textFaint)),
            const SizedBox(height: 6),
            TextField(
              controller: _name,
              enabled: !busy,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(hintText: 'Optional name'),
            ),
            const SizedBox(height: 14),
            Text('Email (admin label)', style: AppTokens.sectionLabel(t.textFaint)),
            const SizedBox(height: 6),
            TextField(
              controller: _email,
              enabled: !busy,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                hintText: 'Shown in admin lists',
                helperText: 'Does not change their Supabase login email.',
              ),
            ),
            const SizedBox(height: 14),
            Text('Membership', style: AppTokens.sectionLabel(t.textFaint)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final type in _UserType.values)
                  ChoiceChip(
                    label: Text(_typeLabel(type)),
                    selected: _type == type,
                    onSelected: busy
                        ? null
                        : (_) => setState(() {
                              _type = type;
                              if (_type == _UserType.lifetime ||
                                  _type == _UserType.free) {
                                _expiresAt = null;
                              } else {
                                _expiresAt = DateTime.now().add(
                                  Duration(
                                    days: _type == _UserType.yearly ? 365 : 30,
                                  ),
                                );
                              }
                            }),
                  ),
              ],
            ),
            if (_type == _UserType.lifetime) ...[
              const SizedBox(height: 10),
              Text(
                'Lifetime access — no expiry. Premium until you revoke it.',
                style: TextStyle(fontSize: 12.5, color: t.textMuted),
              ),
            ],
            if (_type != _UserType.free && _type != _UserType.lifetime) ...[
              const SizedBox(height: 14),
              Text('Expires', style: AppTokens.sectionLabel(t.textFaint)),
              const SizedBox(height: 6),
              OutlinedButton.icon(
                onPressed: busy ? null : _pickExpiry,
                icon: const Icon(Icons.event_outlined, size: 18),
                label: Text(
                  _expiresAt == null
                      ? 'Pick expiry date'
                      : 'Expires ${_formatDay(_expiresAt!)}',
                ),
                style: OutlinedButton.styleFrom(
                  alignment: Alignment.centerLeft,
                  minimumSize: const Size.fromHeight(48),
                ),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton(
              onPressed: busy ? null : _save,
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              child: _saving
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Save changes'),
            ),
            const SizedBox(height: 8),
            TextButton(
              // The page confirms and deletes, so a partial result is
              // handled in one place instead of being dropped here.
              onPressed: busy
                  ? null
                  : () => Navigator.pop(context, _EditorOutcome.deleteRequested),
              style: TextButton.styleFrom(foregroundColor: t.pdfBadge),
              child: const Text('Delete user'),
            ),
          ],
        ),
      ),
    );
  }
}
