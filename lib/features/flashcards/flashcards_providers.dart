import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/ai/ai_gateway_client.dart';
import '../../core/db/database.dart';
import '../auth/providers.dart';
import 'flashcard_generator.dart';
import 'flashcards_repository.dart';
import 'srs.dart';

/// Scoped to the signed-in account, like the library: rebuilt (and
/// re-filtered) the moment someone signs in or out.
final flashcardsRepositoryProvider = Provider<FlashcardsRepository>((ref) {
  final user = ref.watch(authStateProvider).asData?.value;
  return FlashcardsRepository(ref.watch(databaseProvider), ownerUid: user?.uid);
});

/// A deck plus what is waiting in it right now.
class DeckSummary {
  const DeckSummary({
    required this.deck,
    required this.due,
    required this.fresh,
  });

  final FlashcardDeck deck;

  /// Learned cards whose review has come round.
  final int due;

  /// Cards never studied.
  final int fresh;

  int get waiting => due + fresh;
  bool get hasWork => waiting > 0;

  /// What the tile says under the title.
  String get statusLabel {
    if (deck.cardCount == 0) return 'Empty deck';
    if (!hasWork) return 'All caught up';
    final parts = <String>[
      if (due > 0) '$due due',
      if (fresh > 0) '$fresh new',
    ];
    return parts.join(' · ');
  }
}

/// Decks with their due counts, newest first.
///
/// Counted on read rather than stored, unlike `cardCount`: "due" is a
/// function of the clock, so a persisted number would be wrong by morning.
/// One query for all cards and a group-by here, rather than a count per
/// deck — the list renders every tile at once.
final deckSummariesProvider = StreamProvider<List<DeckSummary>>((ref) {
  final db = ref.watch(databaseProvider);

  // Through the repository, so the list is the signed-in account's decks and
  // not every deck on this device.
  final decks = ref.watch(flashcardsRepositoryProvider).watchDecks();

  return decks.asyncMap((rows) async {
    if (rows.isEmpty) return const <DeckSummary>[];

    final cards = await (db.select(
      db.flashcards,
    )..where((c) => c.deletedAt.isNull())).get();

    final byDeck = <String, List<Flashcard>>{};
    for (final card in cards) {
      (byDeck[card.deckId] ??= []).add(card);
    }

    final now = DateTime.now();
    final out = [
      for (final deck in rows)
        () {
          final counts = countWaiting(
            byDeck[deck.id] ?? const <Flashcard>[],
            stateOf: srsStateOf,
            now: now,
          );
          return DeckSummary(deck: deck, due: counts.due, fresh: counts.fresh);
        }(),
    ];
    out.sort((a, b) => b.deck.createdAt.compareTo(a.deck.createdAt));
    return out;
  });
});

/// Decks made from one document, newest first — its flashcard history.
///
/// Filtered from [deckSummariesProvider] rather than queried separately, so
/// the due counts are computed once and the editor and the deck list can
/// never disagree about what is waiting. Local rows only: this has to work
/// on a plane, which is when people study.
final documentDeckSummariesProvider =
    Provider.family<AsyncValue<List<DeckSummary>>, String>((ref, documentId) {
      return ref
          .watch(deckSummariesProvider)
          .whenData(
            (decks) => [
              for (final d in decks)
                if (d.deck.documentId == documentId) d,
            ],
          );
    });

/// Cards in one deck, in authoring order.
final deckCardsProvider = StreamProvider.family<List<Flashcard>, String>((
  ref,
  deckId,
) {
  return ref.watch(flashcardsRepositoryProvider).watchCards(deckId);
});

/// The session queue for a deck, built once when the screen opens.
///
/// A plain Future, not a stream: recomputing mid-session as each answer
/// lands would reshuffle the queue under the learner's hands.
final studySessionProvider = FutureProvider.family<List<Flashcard>, String>((
  ref,
  deckId,
) async {
  final cards = await ref.read(flashcardsRepositoryProvider).cardsIn(deckId);
  return buildSession(cards, stateOf: srsStateOf, now: DateTime.now());
});

/// Total cards waiting across every deck — the badge on the entry point.
final flashcardsWaitingProvider = Provider<int>((ref) {
  return ref
      .watch(deckSummariesProvider)
      .maybeWhen(
        data: (decks) => decks.fold<int>(0, (sum, d) => sum + d.waiting),
        orElse: () => 0,
      );
});

/// Generates a deck from a document's extracted page text.
///
/// Lives behind a provider so the editor can call it without knowing about
/// the gateway client, the prompt, or how a deck is written.
final flashcardGeneratorProvider = Provider<FlashcardDeckGenerator>((ref) {
  return FlashcardDeckGenerator(
    ai: AiGatewayClient(),
    repo: ref.watch(flashcardsRepositoryProvider),
  );
});

class FlashcardDeckGenerator {
  FlashcardDeckGenerator({required this.ai, required this.repo});

  final AiGatewayClient ai;
  final FlashcardsRepository repo;

  /// Generates and saves a deck. Returns the new deck's id.
  Future<String> run({
    required List<SourcePage> pages,
    required int count,
    required String title,
    String? documentId,
    String sourceLabel = '',
    String? additionalInstructions,
    bool problemSolving = false,
  }) async {
    final cards = await generateFlashcards(
      ai: ai,
      pages: pages,
      count: count,
      documentId: documentId,
      additionalInstructions: additionalInstructions,
      problemSolving: problemSolving,
    );
    return repo.createDeck(
      title: title,
      cards: cards,
      documentId: documentId,
      sourceLabel: sourceLabel,
      generated: true,
    );
  }
}
