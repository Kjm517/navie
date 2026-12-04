import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/db/database.dart';
import 'srs.dart';

/// A review that was not written: the card is gone, or belongs to another
/// account than the one now signed in.
///
/// Thrown rather than returning the card unchanged, which the study screen
/// could not tell from a saved answer -- it counted, and re-queued, answers
/// that were never stored.
class ReviewNotRecorded implements Exception {
  const ReviewNotRecorded();

  @override
  String toString() =>
      'That card is no longer in this account. Reopen the deck to continue.';
}

/// A card the user is about to write, before it has an id.
class DraftCard {
  const DraftCard({
    required this.front,
    required this.back,
    this.hint,
    this.sourcePage,
  });

  final String front;
  final String back;
  final String? hint;
  final int? sourcePage;
}

/// Reads and writes decks and cards, and records reviews.
///
/// Every write bumps `updatedAt` and sets `dirty`, which is what makes the
/// row leave this device — see `SyncedTable` and `sync_engine.dart`. Forget
/// that on one path and the change simply never syncs, silently.
class FlashcardsRepository {
  FlashcardsRepository(this._db, {Uuid? uuid, this.ownerUid})
      : _uuid = uuid ?? const Uuid();

  final AppDatabase _db;
  final Uuid _uuid;

  /// The signed-in account, or null in local-only mode. Reads see this
  /// account's decks plus unowned ones (made before sign-in, adopted on the
  /// next sync) -- never another account's.
  final String? ownerUid;

  Expression<bool> _owned($FlashcardDecksTable d) => ownerUid == null
      ? d.ownerUid.isNull()
      : d.ownerUid.isNull() | d.ownerUid.equals(ownerUid!);

  /// True for cards in a deck [_owned] admits.
  ///
  /// Cards carry no owner of their own -- they belong to whoever owns their
  /// deck -- so every card read and write goes through this. Without it a
  /// deck id was enough to read, edit, delete or review another account's
  /// cards on a shared device.
  Expression<bool> _cardOwned($FlashcardsTable c) {
    final decks = _db.flashcardDecks;
    final ownedIds = _db.selectOnly(decks)
      ..addColumns([decks.id])
      ..where(_owned(decks));
    return c.deckId.isInQuery(ownedIds);
  }

  // ---- Reads ---------------------------------------------------------------

  /// Decks, newest first. Soft-deleted ones are excluded.
  Stream<List<FlashcardDeck>> watchDecks() {
    final q = _db.select(_db.flashcardDecks)
      ..where((d) => d.deletedAt.isNull() & _owned(d))
      ..orderBy([(d) => OrderingTerm.desc(d.createdAt)]);
    return q.watch();
  }

  /// Decks generated from one document.
  Stream<List<FlashcardDeck>> watchDecksForDocument(String documentId) {
    final q = _db.select(_db.flashcardDecks)
      ..where(
        (d) =>
            d.documentId.equals(documentId) & d.deletedAt.isNull() & _owned(d),
      )
      ..orderBy([(d) => OrderingTerm.desc(d.createdAt)]);
    return q.watch();
  }

  Stream<List<Flashcard>> watchCards(String deckId) {
    final q = _db.select(_db.flashcards)
      ..where(
        (c) => c.deckId.equals(deckId) & c.deletedAt.isNull() & _cardOwned(c),
      )
      ..orderBy([(c) => OrderingTerm.asc(c.orderIndex)]);
    return q.watch();
  }

  Future<List<Flashcard>> cardsIn(String deckId) {
    final q = _db.select(_db.flashcards)
      ..where(
        (c) => c.deckId.equals(deckId) & c.deletedAt.isNull() & _cardOwned(c),
      )
      ..orderBy([(c) => OrderingTerm.asc(c.orderIndex)]);
    return q.get();
  }

  Future<Flashcard?> _ownedCard(String cardId) {
    return (_db.select(_db.flashcards)
          ..where((c) => c.id.equals(cardId) & _cardOwned(c)))
        .getSingleOrNull();
  }

  Future<FlashcardDeck?> deck(String deckId) {
    return (_db.select(_db.flashcardDecks)
          ..where((d) => d.id.equals(deckId) & _owned(d)))
        .getSingleOrNull();
  }

  // ---- Writes --------------------------------------------------------------

  /// Creates a deck and its cards in one transaction.
  ///
  /// Atomic on purpose: a deck row that exists with no cards is a dead tile
  /// in the list that the user has to work out how to get rid of, and a
  /// generation that fails halfway is exactly when that would happen.
  Future<String> createDeck({
    required String title,
    required List<DraftCard> cards,
    String? documentId,
    String sourceLabel = '',
    bool generated = false,
  }) async {
    final deckId = _uuid.v4();
    final now = DateTime.now();

    await _db.transaction(() async {
      await _db.into(_db.flashcardDecks).insert(
            FlashcardDecksCompanion.insert(
              id: deckId,
              documentId: Value(documentId),
              title: title,
              sourceLabel: Value(sourceLabel),
              cardCount: Value(cards.length),
              ownerUid: Value(ownerUid),
              generated: Value(generated),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _insertCards(deckId, cards, startIndex: 0, now: now);
    });
    return deckId;
  }

  Future<void> addCards(String deckId, List<DraftCard> cards) async {
    if (cards.isEmpty) return;
    final now = DateTime.now();
    await _db.transaction(() async {
      // A deleted deck's tombstone still matches [deck]; a live card under
      // it would be hidden from the list yet read, and synced, as live.
      final target = await deck(deckId);
      if (target == null || target.deletedAt != null) return;
      await _insertCards(
        deckId,
        cards,
        startIndex: await _nextOrderIndex(deckId),
        now: now,
      );
      await _refreshCardCount(deckId, now: now);
    });
  }

  /// One past the highest `orderIndex` in the deck, deleted cards included.
  ///
  /// Not the live card count: after a delete the count is lower than the
  /// last index, so new cards were numbered into the range the survivors
  /// already used and sorted in among them instead of after them.
  Future<int> _nextOrderIndex(String deckId) async {
    final maxIndex = _db.flashcards.orderIndex.max();
    final query = _db.selectOnly(_db.flashcards)
      ..addColumns([maxIndex])
      ..where(_db.flashcards.deckId.equals(deckId));
    final row = await query.getSingle();
    final highest = row.read(maxIndex);
    return highest == null ? 0 : highest + 1;
  }

  Future<void> _insertCards(
    String deckId,
    List<DraftCard> cards, {
    required int startIndex,
    required DateTime now,
  }) async {
    await _db.batch((batch) {
      for (var i = 0; i < cards.length; i++) {
        final card = cards[i];
        batch.insert(
          _db.flashcards,
          FlashcardsCompanion.insert(
            id: _uuid.v4(),
            deckId: deckId,
            front: card.front,
            back: card.back,
            hint: Value(card.hint),
            sourcePage: Value(card.sourcePage),
            orderIndex: Value(startIndex + i),
            updatedAt: Value(now),
            // dueAt stays null: a new card is introduced by the session
            // builder, not by becoming overdue.
          ),
        );
      }
    });
  }

  Future<void> updateCard(
    String cardId, {
    String? front,
    String? back,
    String? hint,
  }) async {
    final now = DateTime.now();
    await (_db.update(_db.flashcards)
          ..where((c) => c.id.equals(cardId) & _cardOwned(c)))
        .write(
      FlashcardsCompanion(
        front: front == null ? const Value.absent() : Value(front),
        back: back == null ? const Value.absent() : Value(back),
        hint: hint == null ? const Value.absent() : Value(hint),
        updatedAt: Value(now),
        dirty: const Value(true),
      ),
    );
  }

  Future<void> renameDeck(String deckId, String title) async {
    await (_db.update(_db.flashcardDecks)
          ..where((d) => d.id.equals(deckId) & _owned(d)))
        .write(
      FlashcardDecksCompanion(
        title: Value(title),
        updatedAt: Value(DateTime.now()),
        dirty: const Value(true),
      ),
    );
  }

  /// Soft-deletes a card and corrects the deck's count.
  ///
  /// Soft, not hard: a hard delete cannot be replicated — the other device
  /// has no row to learn about, so the card would reappear on the next pull.
  Future<void> deleteCard(String cardId) async {
    final now = DateTime.now();
    final card = await _ownedCard(cardId);
    if (card == null) return;

    await _db.transaction(() async {
      // The owner predicate is on the write itself, so the check and the
      // tombstone are one statement: if the deck changed hands since the
      // read above, this matches nothing.
      await (_db.update(_db.flashcards)
            ..where((c) => c.id.equals(cardId) & _cardOwned(c)))
          .write(
        FlashcardsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          dirty: const Value(true),
        ),
      );
      await _refreshCardCount(card.deckId, now: now);
    });
  }

  /// Soft-deletes a deck. Cards go with it, for the same replication reason.
  Future<void> deleteDeck(String deckId) async {
    final now = DateTime.now();
    await _db.transaction(() async {
      // Checked first, because the card update below matches on deck id
      // alone -- it must not run for a deck this account does not own.
      if (await deck(deckId) == null) return;
      await (_db.update(_db.flashcardDecks)..where((d) => d.id.equals(deckId)))
          .write(
        FlashcardDecksCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          dirty: const Value(true),
        ),
      );
      await (_db.update(_db.flashcards)
            ..where((c) => c.deckId.equals(deckId) & c.deletedAt.isNull()))
          .write(
        FlashcardsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          dirty: const Value(true),
        ),
      );
    });
  }

  /// Recomputes `cardCount` from the cards that actually exist.
  ///
  /// Derived and stored rather than counted on read: the deck list renders
  /// every tile at once, and a count query per tile is a query per frame
  /// while scrolling.
  Future<void> _refreshCardCount(String deckId, {DateTime? now}) async {
    final at = now ?? DateTime.now();
    final count = _db.flashcards.id.count();
    final query = _db.selectOnly(_db.flashcards)..addColumns([count]);
    query.where(_db.flashcards.deckId.equals(deckId));
    query.where(_db.flashcards.deletedAt.isNull());
    final row = await query.getSingle();

    await (_db.update(_db.flashcardDecks)..where((d) => d.id.equals(deckId)))
        .write(
      FlashcardDecksCompanion(
        cardCount: Value(row.read(count) ?? 0),
        updatedAt: Value(at),
        dirty: const Value(true),
      ),
    );
  }

  // ---- Review --------------------------------------------------------------

  /// Records one answer and reschedules the card.
  ///
  /// The deck row is deliberately *not* touched: a review changes nothing
  /// the deck list displays, and marking the deck dirty on every answer would
  /// push a redundant record for each card reviewed.
  ///
  /// Schedules from the row as stored, not from [card]: the study screen
  /// re-queues a card answered "Again" and shows it a second time in the
  /// same sitting, and scheduling from that stale snapshot overwrote the
  /// lapse and the reduced ease the first answer had just saved. Returns the
  /// card as now stored, for the caller to re-queue.
  ///
  /// A card that is not this account's -- or no longer exists -- throws
  /// [ReviewNotRecorded] and nothing is written: scheduling from the
  /// caller's copy would write a row this account does not own.
  Future<Flashcard> recordReview(
    Flashcard card,
    ReviewGrade grade, {
    DateTime? now,
  }) {
    return _db.transaction(() async {
      final current = await _ownedCard(card.id);
      if (current == null) throw const ReviewNotRecorded();
      final next = applyReview(srsStateOf(current), grade, now: now);
      final updated = current.copyWith(
        ease: next.ease,
        intervalDays: next.intervalDays,
        repetitions: next.repetitions,
        lapses: next.lapses,
        dueAt: Value(next.dueAt),
        lastReviewedAt: Value(next.lastReviewedAt),
        updatedAt: next.lastReviewedAt ?? DateTime.now(),
        dirty: true,
      );
      await (_db.update(_db.flashcards)..where((c) => c.id.equals(card.id)))
          .write(updated.toCompanion(false));
      return updated;
    });
  }
}

/// Lifts the SM-2 columns off a row into the value the scheduler works with.
SrsState srsStateOf(Flashcard card) => SrsState(
      ease: card.ease,
      intervalDays: card.intervalDays,
      repetitions: card.repetitions,
      lapses: card.lapses,
      dueAt: card.dueAt,
      lastReviewedAt: card.lastReviewedAt,
    );
