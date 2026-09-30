import 'package:shared_preferences/shared_preferences.dart';

/// Where the incremental sync cursor lives between app launches.
///
/// Without one, every launch is a full pull. That is invisible on a phone,
/// which keeps the app alive for days, and obvious on the web, where a refresh
/// is a cold start: the whole account came down again on every reload.
///
/// Reads are synchronous on purpose. The engine needs its cursor before the
/// first sync is scheduled, and an await there would either race the first run
/// or make the constructor async for the sake of one string.
abstract class SyncCursorStore {
  /// When this account last completed a sync on this device, or null if it
  /// never has — which is the one case that should pull everything.
  DateTime? read(String uid);

  Future<void> write(String uid, DateTime at);

  Future<void> clear(String uid);
}

/// The real store: one key per account, so two people sharing a device do not
/// inherit each other's cursor.
class PrefsSyncCursorStore implements SyncCursorStore {
  const PrefsSyncCursorStore(this._prefs);

  final SharedPreferences _prefs;

  static String _key(String uid) => 'sync_cursor_$uid';

  @override
  DateTime? read(String uid) {
    final raw = _prefs.getString(_key(uid));
    if (raw == null || raw.isEmpty) return null;
    final at = DateTime.tryParse(raw);
    // A cursor in the future would skip everything until the clock caught up.
    // Treat a nonsense value as "never synced" rather than trusting it.
    if (at == null || at.isAfter(DateTime.now().add(const Duration(days: 1)))) {
      return null;
    }
    return at;
  }

  @override
  Future<void> write(String uid, DateTime at) =>
      _prefs.setString(_key(uid), at.toUtc().toIso8601String());

  @override
  Future<void> clear(String uid) => _prefs.remove(_key(uid));
}

/// For tests, and for a build with no preferences available.
class MemorySyncCursorStore implements SyncCursorStore {
  final Map<String, DateTime> _cursors = {};

  @override
  DateTime? read(String uid) => _cursors[uid];

  @override
  Future<void> write(String uid, DateTime at) async => _cursors[uid] = at;

  @override
  Future<void> clear(String uid) async => _cursors.remove(uid);
}
