import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/db/database.dart';
import 'srs.dart';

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
  FlashcardsRepository(this._db, [Uuid? uuid]) : _uuid = uuid ?? const Uuid();

  final AppDatabase _db;
  final Uuid _uuid;

  // ---- Reads ---------------------------------------------------------------

  /// Decks, newest first. Soft-deleted ones are excluded.
  Stream<List<FlashcardDeck>> watchDecks() {
    final q = _db.select(_db.flashcardDecks)
      ..where((d) => d.deletedAt.isNull())
      ..orderBy([(d) => OrderingTerm.desc(d.createdAt)]);
    return q.watch();
  }

  /// Decks generated from one document.
  Stream<List<FlashcardDeck>> watchDecksForDocument(String documentId) {
    final q = _db.select(_db.flashcardDecks)
      ..where((d) => d.documentId.equals(documentId) & d.deletedAt.isNull())
      ..orderBy([(d) => OrderingTerm.desc(d.createdAt)]);
    return q.watch();
  }

  Stream<List<Flashcard>> watchCards(String deckId) {
    final q = _db.select(_db.flashcards)
      ..where((c) => c.deckId.equals(deckId) & c.deletedAt.isNull())
      ..orderBy([(c) => OrderingTerm.asc(c.orderIndex)]);
    return q.watch();
  }

  Future<List<Flashcard>> cardsIn(String deckId) {
    final q = _db.select(_db.flashcards)
      ..where((c) => c.deckId.equals(deckId) & c.deletedAt.isNull())
      ..orderBy([(c) => OrderingTerm.asc(c.orderIndex)]);
    return q.get();
  }

  Future<FlashcardDeck?> deck(String deckId) {
    return (_db.select(_db.flashcardDecks)
          ..where((d) => d.id.equals(deckId)))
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
      final existing = await cardsIn(deckId);
      await _insertCards(
        deckId,
        cards,
        startIndex: existing.length,
        now: now,
      );
      await _refreshCardCount(deckId, now: now);
    });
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
    await (_db.update(_db.flashcards)..where((c) => c.id.equals(cardId)))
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
    await (_db.update(_db.flashcardDecks)..where((d) => d.id.equals(deckId)))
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
    final card = await (_db.select(_db.flashcards)
          ..where((c) => c.id.equals(cardId)))
        .getSingleOrNull();
    if (card == null) return;

    await _db.transaction(() async {
      await (_db.update(_db.flashcards)..where((c) => c.id.equals(cardId)))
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
  Future<void> recordReview(
    Flashcard card,
    ReviewGrade grade, {
    DateTime? now,
  }) async {
    final next = applyReview(srsStateOf(card), grade, now: now);
    await (_db.update(_db.flashcards)..where((c) => c.id.equals(card.id)))
        .write(
      FlashcardsCompanion(
        ease: Value(next.ease),
        intervalDays: Value(next.intervalDays),
        repetitions: Value(next.repetitions),
        lapses: Value(next.lapses),
        dueAt: Value(next.dueAt),
        lastReviewedAt: Value(next.lastReviewedAt),
        updatedAt: Value(next.lastReviewedAt ?? DateTime.now()),
        dirty: const Value(true),
      ),
    );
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
