import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/db/database.dart';
import 'package:notably/core/models/enums.dart';

/// A local database whose recorded version is ahead of its tables: what a
/// browser holds after a different build of the app used the same origin.
/// The upgrade steps trust the version, so only the open-time repair can
/// bring the missing tables back.
void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('notably_repair_');
    file = File('${dir.path}/notably.sqlite');
  });

  tearDown(() async {
    // Windows refuses to delete a file a connection still holds.
    for (var i = 0; i < 5 && dir.existsSync(); i++) {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('a healthy database has nothing to repair', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    expect(await db.createMissingTables(), isEmpty);
  });

  test('reopening a v18 file without the flashcard tables recreates them',
      () async {
    // 1. A complete, current database with a document in it.
    var db = AppDatabase(NativeDatabase(file));
    await db.into(db.documents).insert(DocumentsCompanion.insert(
          id: 'doc-1',
          type: DocumentType.values.first,
          title: const Value('Kept'),
        ));
    // 2. Damage it the way the browser was damaged: tables gone, version kept.
    await db.customStatement('DROP TABLE flashcards');
    await db.customStatement('DROP TABLE flashcard_decks');
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), db.schemaVersion);
    await db.close();

    // 3. Reopen: the upgrade steps do not run (same version); repair must.
    db = AppDatabase(NativeDatabase(file));

    // The query from the bug report now works instead of "no such table".
    await db.customStatement(
      'UPDATE "flashcard_decks" SET "updated_at" = 0, "dirty" = 0, '
      '"owner_uid" = \'u\' WHERE "owner_uid" IS NULL',
    );
    final tables = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table' "
          "AND name IN ('flashcard_decks', 'flashcards')",
        )
        .get();
    expect(tables.map((r) => r.read<String>('name')).toSet(),
        {'flashcard_decks', 'flashcards'});

    // Nothing that existed was touched.
    final doc = await db
        .customSelect("SELECT title FROM documents WHERE id = 'doc-1'")
        .getSingle();
    expect(doc.read<String>('title'), 'Kept');
    await db.close();
  });
}
