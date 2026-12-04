import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/db/database.dart';
import 'package:notably/core/models/enums.dart';
import 'package:notably/features/flashcards/flashcards_repository.dart';
import 'package:notably/features/flashcards/srs.dart';

/// Repository behaviour that only shows up against a real database:
/// transactions, soft deletes, the denormalised count, and — the one that
/// fails silently in production — whether a write actually marks the row
/// dirty so sync picks it up.
void main() {
  late AppDatabase db;
  late FlashcardsRepository repo;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    repo = FlashcardsRepository(db);
  });

  tearDown(() async => db.close());

  List<DraftCard> draft(int n) => [
        for (var i = 0; i < n; i++)
          DraftCard(front: 'Q$i', back: 'A$i', sourcePage: i + 1),
      ];

  group('creating a deck', () {
    test('writes the deck and its cards together', () async {
      final id = await repo.createDeck(title: 'Cell biology', cards: draft(3));

      final deck = await repo.deck(id);
      expect(deck, isNotNull);
      expect(deck!.title, 'Cell biology');
      expect(await repo.cardsIn(id), hasLength(3));
    });

    test('stores the card count rather than making the list count rows',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(7));
      expect((await repo.deck(id))!.cardCount, 7);
    });

    test('keeps the order the cards were written in', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(4));
      final cards = await repo.cardsIn(id);
      expect(cards.map((c) => c.front), ['Q0', 'Q1', 'Q2', 'Q3']);
      expect(cards.map((c) => c.orderIndex), [0, 1, 2, 3]);
    });

    test('marks everything dirty, or none of it would ever sync', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(2));
      expect((await repo.deck(id))!.dirty, isTrue);
      expect((await repo.cardsIn(id)).every((c) => c.dirty), isTrue);
    });

    test('new cards start unscheduled, not overdue', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(2));
      for (final card in await repo.cardsIn(id)) {
        expect(card.dueAt, isNull);
        expect(srsStateOf(card).isNew, isTrue);
        expect(card.ease, 2.5);
      }
    });

    test('a deck with no source document is allowed', () async {
      final id = await repo.createDeck(title: 'Hand-made', cards: draft(1));
      expect((await repo.deck(id))!.documentId, isNull);
    });
  });

  group('editing', () {
    test('adding cards continues the ordering and updates the count',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(2));
      await repo.addCards(id, [
        const DraftCard(front: 'extra', back: 'added later'),
      ]);

      final cards = await repo.cardsIn(id);
      expect(cards, hasLength(3));
      expect(cards.last.front, 'extra');
      expect(cards.last.orderIndex, 2);
      expect((await repo.deck(id))!.cardCount, 3);
    });

    test('cards added after a delete go after the survivors, not among them',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(3));
      final first = (await repo.cardsIn(id)).first;
      await repo.deleteCard(first.id);

      await repo.addCards(id, [const DraftCard(front: 'New', back: 'N')]);

      final cards = await repo.cardsIn(id);
      expect(cards.map((c) => c.front), ['Q1', 'Q2', 'New']);
      expect(cards.last.orderIndex, 3);
    });

    test('cards cannot be added to a deleted deck', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      await repo.deleteDeck(id);

      await repo.addCards(id, draft(2));

      final live = await (db.select(db.flashcards)
            ..where((c) => c.deckId.equals(id) & c.deletedAt.isNull()))
          .get();
      expect(live, isEmpty);
    });

    test('adding an empty list is a no-op, not an empty transaction',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(2));
      final before = (await repo.deck(id))!.updatedAt;
      await repo.addCards(id, const []);
      expect((await repo.deck(id))!.updatedAt, before);
    });

    test('editing a card leaves its schedule alone', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      var card = (await repo.cardsIn(id)).single;
      await repo.recordReview(card, ReviewGrade.good);
      card = (await repo.cardsIn(id)).single;
      final due = card.dueAt;

      await repo.updateCard(card.id, front: 'corrected');
      final after = (await repo.cardsIn(id)).single;

      expect(after.front, 'corrected');
      // Fixing a typo must not cost the learner their review history.
      expect(after.dueAt, due);
      expect(after.repetitions, 1);
    });

    test('renaming a deck marks it dirty', () async {
      final id = await repo.createDeck(title: 'Old', cards: draft(1));
      await db.customStatement(
        'UPDATE flashcard_decks SET dirty = 0 WHERE id = ?',
        [id],
      );
      await repo.renameDeck(id, 'New');

      final deck = (await repo.deck(id))!;
      expect(deck.title, 'New');
      expect(deck.dirty, isTrue);
    });
  });

  group('deleting', () {
    test('a deleted card is soft-deleted, so the delete can replicate',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(3));
      final card = (await repo.cardsIn(id)).first;
      await repo.deleteCard(card.id);

      // Gone from the deck...
      expect(await repo.cardsIn(id), hasLength(2));
      // ...but the row survives, carrying the tombstone the other device
      // needs. A hard delete leaves nothing to replicate, and the card comes
      // back on the next pull.
      final raw = await (db.select(db.flashcards)
            ..where((c) => c.id.equals(card.id)))
          .getSingle();
      expect(raw.deletedAt, isNotNull);
      expect(raw.dirty, isTrue);
    });

    test('deleting a card corrects the stored count', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(3));
      await repo.deleteCard((await repo.cardsIn(id)).first.id);
      expect((await repo.deck(id))!.cardCount, 2);
    });

    test('deleting a card that does not exist does nothing', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(2));
      await repo.deleteCard('no-such-card');
      expect((await repo.deck(id))!.cardCount, 2);
    });

    test('deleting a deck takes its cards with it', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(3));
      await repo.deleteDeck(id);

      expect(await repo.cardsIn(id), isEmpty);
      final raw = await (db.select(db.flashcards)
            ..where((c) => c.deckId.equals(id)))
          .get();
      expect(raw, hasLength(3));
      expect(raw.every((c) => c.deletedAt != null && c.dirty), isTrue);
    });

    test('a deleted deck leaves the list', () async {
      final keep = await repo.createDeck(title: 'Keep', cards: draft(1));
      final drop = await repo.createDeck(title: 'Drop', cards: draft(1));
      await repo.deleteDeck(drop);

      final decks = await repo.watchDecks().first;
      expect(decks.map((d) => d.id), [keep]);
    });
  });

  group('reviewing', () {
    test('an answer is written back to the card', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      final card = (await repo.cardsIn(id)).single;
      final at = DateTime.utc(2026, 5, 1, 12);

      await repo.recordReview(card, ReviewGrade.good, now: at);
      final after = (await repo.cardsIn(id)).single;

      expect(after.repetitions, 1);
      expect(after.intervalDays, 1);
      // Compared as instants: drift stores epoch seconds, so a UTC value
      // written here reads back as the same moment in local time, and
      // DateTime equality distinguishes the two flavours.
      expect(after.dueAt!.toUtc(), at.add(const Duration(days: 1)));
      expect(after.lastReviewedAt!.toUtc(), at);
      expect(after.dirty, isTrue);
    });

    test('a review does not touch the deck row', () async {
      // Marking the deck dirty on every answer would push one redundant deck
      // record per card reviewed, for a row whose displayed fields are
      // unchanged.
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      await db.customStatement(
        'UPDATE flashcard_decks SET dirty = 0 WHERE id = ?',
        [id],
      );
      final before = (await repo.deck(id))!.updatedAt;

      await repo.recordReview((await repo.cardsIn(id)).single,
          ReviewGrade.good);

      final deck = (await repo.deck(id))!;
      expect(deck.dirty, isFalse);
      expect(deck.updatedAt, before);
    });

    test('failing a card records the lapse and keeps it in the session',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      final at = DateTime.utc(2026, 5, 1, 12);
      var card = (await repo.cardsIn(id)).single;

      await repo.recordReview(card, ReviewGrade.good, now: at);
      card = (await repo.cardsIn(id)).single;
      await repo.recordReview(card, ReviewGrade.again, now: at);
      card = (await repo.cardsIn(id)).single;

      expect(card.lapses, 1);
      expect(card.repetitions, 0);
      expect(srsStateOf(card).isDue(at), isTrue);
    });

    test('a studied deck builds a session of what is actually waiting',
        () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(5));
      final at = DateTime.utc(2026, 5, 1, 12);

      // Answer two; they schedule into the future and drop out of today.
      final cards = await repo.cardsIn(id);
      await repo.recordReview(cards[0], ReviewGrade.good, now: at);
      await repo.recordReview(cards[1], ReviewGrade.easy, now: at);

      final session = buildSession(
        await repo.cardsIn(id),
        stateOf: srsStateOf,
        now: at.add(const Duration(hours: 1)),
      );
      expect(session, hasLength(3));
      expect(session.every((c) => srsStateOf(c).isNew), isTrue);
    });
  });

  group('scoping to a document', () {
    test('only returns decks generated from that document', () async {
      await db.into(db.documents).insert(
            DocumentsCompanion.insert(
              id: 'doc-1',
              type: DocumentType.notebook,
              title: const Value('Biology notes'),
            ),
          );
      final linked = await repo.createDeck(
        title: 'From the PDF',
        cards: draft(1),
        documentId: 'doc-1',
      );
      await repo.createDeck(title: 'Standalone', cards: draft(1));

      final decks = await repo.watchDecksForDocument('doc-1').first;
      expect(decks.map((d) => d.id), [linked]);
    });
  });

  group('one sitting', () {
    test('a card answered Again twice keeps both lapses', () async {
      final id = await repo.createDeck(title: 'Deck', cards: draft(1));
      final card = (await repo.cardsIn(id)).single;
      final at = DateTime.utc(2026, 1, 1);

      // The study screen re-queues the card it was handed back; the original
      // snapshot is deliberately reused here to prove the stored row wins.
      await repo.recordReview(card, ReviewGrade.again, now: at);
      final saved = await repo.recordReview(card, ReviewGrade.again, now: at);

      expect(saved.lapses, 2);
      expect((await repo.cardsIn(id)).single.lapses, 2);
      expect(saved.ease, lessThan(2.5));
    });
  });

  group('accounts on one device', () {
    test("decks are not readable by another account", () async {
      final a = FlashcardsRepository(db, ownerUid: 'a');
      final b = FlashcardsRepository(db, ownerUid: 'b');
      final aDeck = await a.createDeck(title: 'A', cards: draft(1));

      expect(await b.watchDecks().first, isEmpty);
      expect(await b.deck(aDeck), isNull);
      expect((await a.watchDecks().first).single.id, aDeck);
    });

    test("another account's cards cannot be read, edited, deleted or reviewed",
        () async {
      final a = FlashcardsRepository(db, ownerUid: 'a');
      final b = FlashcardsRepository(db, ownerUid: 'b');
      final aDeck = await a.createDeck(title: 'A', cards: draft(2));
      final aCard = (await a.cardsIn(aDeck)).first;

      expect(await b.cardsIn(aDeck), isEmpty);
      expect(await b.watchCards(aDeck).first, isEmpty);

      await b.updateCard(aCard.id, front: 'hijacked');
      await b.deleteCard(aCard.id);
      await b.addCards(aDeck, draft(1));
      await b.renameDeck(aDeck, 'renamed');
      // Reported, not returned unchanged: the study screen would count it.
      await expectLater(
        b.recordReview(aCard, ReviewGrade.good),
        throwsA(isA<ReviewNotRecorded>()),
      );
      await b.deleteDeck(aDeck);

      final after = await a.cardsIn(aDeck);
      expect(after, hasLength(2));
      expect(after.first.front, aCard.front);
      expect(after.first.repetitions, aCard.repetitions);
      final deck = (await a.deck(aDeck))!;
      expect(deck.title, 'A');
      expect(deck.deletedAt, isNull);
      expect(deck.cardCount, 2);
    });

    test('generated decks are marked, hand-made ones are not', () async {
      final made = await repo.createDeck(title: 'Hand', cards: draft(1));
      final gen = await repo.createDeck(
        title: 'AI',
        cards: draft(1),
        generated: true,
      );
      expect((await repo.deck(made))!.generated, isFalse);
      expect((await repo.deck(gen))!.generated, isTrue);
    });
  });
}
