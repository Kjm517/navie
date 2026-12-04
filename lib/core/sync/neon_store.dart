import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:postgrest/postgrest.dart';

import 'remote_store.dart';

/// Postgres-backed [RemoteStore] via the Neon Data API, scoped by RLS to
/// `auth.user_id()`.
///
/// Replaces `SupabaseStore`. The query bodies are deliberately the same — the
/// Data API is PostgREST-compatible, and this talks to it with the same
/// `postgrest` package that `supabase_flutter` wraps internally. What changed
/// is everything around them:
///
///  - **The token arrives per call, not per client.** There is no
///    `Supabase.instance` to read a session from, so the caller supplies
///    [accessToken] and we re-authorise the client before each operation. A
///    sync run that outlives one token therefore keeps working instead of
///    failing halfway with 401s.
///  - **No `apikey` header.** The Data API authenticates on the Bearer token
///    alone.
///  - **No Realtime.** See [watchChanges].
class NeonStore implements RemoteStore {
  NeonStore({
    required this.uid,
    required Future<String?> Function() accessToken,
    String? dataApiUrl,
    PostgrestClient? client,
    this.pollInterval = const Duration(seconds: 30),
  })  : _accessToken = accessToken,
        _client = client ??
            PostgrestClient(
              _requireUrl(dataApiUrl),
              // Ask Postgres to count nothing and return rows as JSON — the
              // defaults are fine, but pinning Accept keeps a proxy from
              // negotiating CSV on us.
              headers: const {'Accept': 'application/json'},
            );

  /// The signed-in user's id. Must equal the `sub` of the token
  /// [accessToken] returns: RLS compares rows against the *token*, while the
  /// queries below filter on this value, so a mismatch reads as "no rows"
  /// rather than as an error.
  final String uid;

  final PostgrestClient _client;
  final Future<String?> Function() _accessToken;

  /// How often [watchChanges] pings. See that method for why it is a poll.
  final Duration pollInterval;

  static String _requireUrl(String? url) {
    final trimmed = (url ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) {
      throw ArgumentError(
        'NeonStore needs the Data API URL (NEON_DATA_API_URL).',
      );
    }
    return trimmed;
  }

  /// Attaches a current token to the client before a request goes out.
  ///
  /// Cheap when the token is still valid — the supplier is expected to return
  /// a cached one — and the one place that turns an expired session into a
  /// clear error instead of a bare 401 from PostgREST.
  Future<void> _authorise() async {
    final token = await _accessToken();
    if (token == null || token.isEmpty) {
      throw StateError('Not signed in: no Neon Auth access token available.');
    }
    _client.setAuth(token);
  }

  String _table(RemoteCollection collection) => switch (collection) {
        RemoteCollection.documents => 'documents',
        RemoteCollection.pages => 'pages',
        RemoteCollection.elements => 'elements',
        RemoteCollection.assets => 'assets',
        RemoteCollection.quizzes => 'quizzes',
        RemoteCollection.userPrefs => 'user_prefs',
        RemoteCollection.flashcardDecks => 'flashcard_decks',
        RemoteCollection.flashcards => 'flashcards',
      };

  /// PostgREST's default max-rows is 1000. A textbook PDF is routinely past
  /// that, so a single `.select()` silently truncates and the other device
  /// never sees the rest of the pages — sync looks "stuck" forever.
  static const int _fetchPageSize = 500;

  @override
  Future<List<RemoteRecord>> fetchChanged(
    RemoteCollection collection, {
    DateTime? since,
    String? parentId,
  }) async {
    await _authorise();
    // RLS already hides other accounts, but Postgres cannot use the
    // (user_id, updated_at) indexes without the predicate spelled out, so a
    // library of any size degrades to a sequential scan on every pull.
    final out = <RemoteRecord>[];
    var from = 0;
    while (true) {
      var query = _client.from(_table(collection)).select().eq('user_id', uid);
      if (collection == RemoteCollection.pages && parentId != null) {
        query = query.eq('document_id', parentId);
      }
      if (collection == RemoteCollection.elements && parentId != null) {
        query = query.eq('page_id', parentId);
      }
      if (since != null) {
        query = query.gte('updated_at', since.toUtc().toIso8601String());
      }
      // Stable order so range pages don't skip/duplicate on ties.
      final rows = await query
          .order('updated_at', ascending: true)
          .order('id', ascending: true)
          .range(from, from + _fetchPageSize - 1);
      for (final row in rows) {
        out.add(_rowToRecord(row));
      }
      if (rows.length < _fetchPageSize) break;
      from += _fetchPageSize;
    }
    return out;
  }

  RemoteRecord _rowToRecord(Map<String, dynamic> row) {
    final rawData = row['data'];
    final data = <String, Object?>{};
    if (rawData is Map) {
      data.addAll(Map<String, Object?>.from(rawData));
    }
    // Ensure nested scopes are present for SyncEngine consumers.
    if (row['document_id'] != null) {
      data.putIfAbsent('documentId', () => row['document_id']);
    }
    if (row['page_id'] != null) {
      data.putIfAbsent('pageId', () => row['page_id']);
    }
    return RemoteRecord(
      id: row['id'] as String,
      data: data,
      updatedAt:
          _readTime(row['updated_at']) ?? DateTime.fromMillisecondsSinceEpoch(0),
      deletedAt: _readTime(row['deleted_at']),
    );
  }

  DateTime? _readTime(Object? value) {
    if (value == null) return null;
    if (value is DateTime) return value.toUtc();
    if (value is String) return DateTime.tryParse(value)?.toUtc();
    return null;
  }

  @override
  Future<void> upsert(
    RemoteCollection collection,
    List<RemoteRecord> records, {
    String? parentId,
  }) async {
    if (records.isEmpty) return;
    await _authorise();
    final table = _table(collection);
    final payload = <Map<String, dynamic>>[];
    for (final record in records) {
      final row = <String, dynamic>{
        'id': record.id,
        'user_id': uid,
        'data': record.data,
        'updated_at': record.updatedAt.toUtc().toIso8601String(),
        'deleted_at': record.deletedAt?.toUtc().toIso8601String(),
      };
      if (collection == RemoteCollection.pages) {
        row['document_id'] =
            parentId ?? record.data['documentId'] as String? ?? '';
      }
      if (collection == RemoteCollection.elements) {
        row['page_id'] = record.data['pageId'] as String?;
      }
      payload.add(row);
    }
    // Chunk to avoid oversized requests.
    const chunkSize = 200;
    for (var i = 0; i < payload.length; i += chunkSize) {
      final chunk = payload.skip(i).take(chunkSize).toList();
      await _client.from(table).upsert(chunk);
    }
  }

  @override
  Future<Uint8List?> fetchInk(String pageId) async {
    await _authorise();
    final row = await _client
        .from('ink')
        .select('bytes, storage, remote_key')
        .eq('user_id', uid)
        .eq('page_id', pageId)
        .maybeSingle();
    if (row == null) return null;
    // R2-backed rows have empty inline bytes — caller must download remote_key.
    if ((row['storage'] as String?) == 'r2') return null;
    return _decodeBytes(row['bytes']);
  }

  @override
  Future<List<RemoteInk>> fetchInkChanged({
    DateTime? since,
    int limit = 50,
  }) async {
    await _authorise();
    var query = _client
        .from('ink')
        .select('page_id, bytes, storage, remote_key, updated_at')
        .eq('user_id', uid);
    if (since != null) {
      query = query.gte('updated_at', since.toUtc().toIso8601String());
    }
    final rows = await query.order('updated_at').limit(limit);
    return _readInkRows(rows).toList();
  }

  @override
  Future<bool> putInk(
    String pageId,
    DateTime updatedAt, {
    Uint8List? bytes,
    String? remoteKey,
  }) async {
    final useR2 = remoteKey != null && remoteKey.isNotEmpty;
    if (!useR2) {
      final payload = bytes;
      if (payload == null) return false;
      // Soft cap kept from the Firestore era (~1 MiB); SyncEngine routes
      // larger pages through R2 and calls again with remoteKey.
      if (payload.lengthInBytes > 900 * 1024) {
        debugPrint(
          'Skipping ink upload for $pageId: '
          '${payload.lengthInBytes} bytes exceeds soft cap',
        );
        return false;
      }
    }
    await _authorise();
    await _client.from('ink').upsert(
      {
        'page_id': pageId,
        'user_id': uid,
        // Empty bytea placeholder when the real payload lives on R2.
        'bytes': useR2 ? kEmptyBytea : encodeBytea(bytes!),
        'storage': useR2 ? 'r2' : 'inline',
        'remote_key': useR2 ? remoteKey : null,
        'updated_at': updatedAt.toUtc().toIso8601String(),
      },
      // `ink` is keyed on (user_id, page_id). Without naming the conflict
      // target PostgREST guesses, and a page re-uploaded from a second device
      // is rejected as a duplicate instead of replacing the old blob.
      onConflict: 'user_id,page_id',
    );
    return true;
  }

  /// Empty bytea, for rows whose real payload lives on R2.
  static const String kEmptyBytea = r'\x';

  /// Renders [bytes] as a Postgres hex literal for a `bytea` column.
  ///
  /// The request body is JSON, and a [Uint8List] encodes as a JSON *array of
  /// integers*. Postgres then hands the text `[1,2,3,...]` to the bytea input
  /// function, which accepts it as escape-format ASCII — so the row stores the
  /// digits of the array rather than the ink. Nothing errors; the blob just
  /// decodes to zero strokes on every other device, which is what made
  /// drawings vanish after the move off Firestore. `\x...` is the one
  /// representation PostgREST round-trips intact.
  ///
  /// Neon reimplemented PostgREST in Rust, so this round trip is re-verified
  /// against the Data API rather than assumed — see `neon_store_test.dart` for
  /// the encoder and docs/neon-migration.md for the live check.
  static String encodeBytea(Uint8List bytes) {
    const hex = '0123456789abcdef';
    // Preallocated: a 900 KB page is 1.8M characters, and growing a
    // StringBuffer a nibble at a time on a phone is not free.
    final chars = List<String>.filled(bytes.length * 2, '0');
    for (var i = 0; i < bytes.length; i++) {
      final byte = bytes[i];
      chars[i * 2] = hex[(byte >> 4) & 0xf];
      chars[i * 2 + 1] = hex[byte & 0xf];
    }
    return r'\x' + chars.join();
  }

  @override
  Future<List<RemoteInk>> fetchInkForPages(List<String> pageIds) async {
    if (pageIds.isEmpty) return const [];
    await _authorise();
    final out = <RemoteInk>[];
    // `in` travels in the URL, so a 1000-page textbook has to go in slices or
    // the request is rejected before it reaches Postgres.
    const chunkSize = 100;
    for (var i = 0; i < pageIds.length; i += chunkSize) {
      final chunk = pageIds.skip(i).take(chunkSize).toList();
      final rows = await _client
          .from('ink')
          .select('page_id, bytes, storage, remote_key, updated_at')
          .eq('user_id', uid)
          .inFilter('page_id', chunk);
      out.addAll(_readInkRows(rows));
    }
    return out;
  }

  Iterable<RemoteInk> _readInkRows(List<Map<String, dynamic>> rows) sync* {
    for (final row in rows) {
      final stamp = _readTime(row['updated_at']);
      if (stamp == null) continue;
      final storage = row['storage'] as String? ?? 'inline';
      final remoteKey = row['remote_key'] as String?;
      if (storage == 'r2' && remoteKey != null && remoteKey.isNotEmpty) {
        yield RemoteInk(
          pageId: row['page_id'] as String,
          remoteKey: remoteKey,
          updatedAt: stamp,
        );
        continue;
      }
      final bytes = _decodeBytes(row['bytes']);
      if (bytes == null) continue;
      yield RemoteInk(
        pageId: row['page_id'] as String,
        bytes: bytes,
        updatedAt: stamp,
      );
    }
  }

  /// Decodes whatever the Data API hands back for a `bytea` column.
  ///
  /// Kept tolerant on purpose: hex (`\x…`) is what PostgREST returns today,
  /// base64 is what a JSON-typed path would produce, and a plain int list is
  /// what some clients do. Guessing wrong here loses strokes silently, so all
  /// three are handled rather than asserted away.
  static Uint8List? _decodeBytes(Object? value) {
    if (value == null) return null;
    if (value is Uint8List) return value;
    if (value is List<int>) return Uint8List.fromList(value);
    if (value is String) {
      if (value.startsWith(r'\x')) {
        final hex = value.substring(2);
        if (hex.length.isOdd) return null;
        final out = Uint8List(hex.length ~/ 2);
        for (var i = 0; i < out.length; i++) {
          final byte = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
          if (byte == null) return null;
          out[i] = byte;
        }
        return out;
      }
      try {
        return Uint8List.fromList(base64Decode(value));
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// Exposed for tests: the hex/base64 decode path is what silently loses ink
  /// when it is wrong, so it is worth asserting directly.
  @visibleForTesting
  static Uint8List? decodeByteaForTest(Object? value) => _decodeBytes(value);

  @override
  Future<RemoteRecord?> fetchById(
    RemoteCollection collection,
    String id, {
    String? parentId,
  }) async {
    await _authorise();
    final row = await _client
        .from(_table(collection))
        .select()
        .eq('id', id)
        .maybeSingle();
    if (row == null) return null;
    return _rowToRecord(row);
  }

  /// Periodic "something may have changed" ping.
  ///
  /// The Supabase build subscribed to `postgres_changes` on all seven tables
  /// and pinged on each. Neon has no drop-in: Neon Realtime exists, but it has
  /// no Dart client and enabling it flips `wal_level` project-wide and restarts
  /// every compute.
  ///
  /// So this is a deliberate, reversible downgrade rather than a gap.
  /// [RemoteStore.watchChanges] already defaults to an empty stream, meaning
  /// the engine is built to work from sync-on-resume, sync-on-local-edit and
  /// the manual cloud tap alone — a timer is strictly better than that, at the
  /// cost of up to [pollInterval] of latency on a second device. The upgrade
  /// path, when that latency starts to annoy, is a Worker SSE endpoint bridging
  /// Neon Realtime; nothing here or in SyncEngine has to change for it.
  @override
  Stream<void> watchChanges() {
    late final StreamController<void> controller;
    Timer? timer;
    controller = StreamController<void>.broadcast(
      onListen: () {
        timer = Timer.periodic(pollInterval, (_) {
          if (!controller.isClosed) controller.add(null);
        });
      },
      onCancel: () {
        timer?.cancel();
        timer = null;
      },
    );
    return controller.stream;
  }
}
