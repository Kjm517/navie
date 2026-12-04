import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/flashcards/flashcard_generator.dart';

/// Parsing is where generation actually fails.
///
/// The model rarely returns nothing; it returns *almost* the right shape —
/// fenced, prefaced with "Here are your cards:", one entry missing a back,
/// the same term twice. Throwing on any of that would lose a whole usable
/// deck over one bad row, so the parser is forgiving and these pin exactly
/// how forgiving.
void main() {
  group('parseFlashcards', () {
    test('reads the documented shape', () {
      final cards = parseFlashcards(
        '{"cards":[{"front":"Mitochondrion","back":"Makes ATP","hint":null,"page":3}]}',
      );
      expect(cards, hasLength(1));
      expect(cards.single.front, 'Mitochondrion');
      expect(cards.single.back, 'Makes ATP');
      expect(cards.single.hint, isNull);
      expect(cards.single.sourcePage, 3);
    });

    test('reads a bare array, which models return about as often', () {
      final cards = parseFlashcards('[{"front":"A","back":"B"}]');
      expect(cards, hasLength(1));
    });

    test('unwraps a ```json fence', () {
      final cards = parseFlashcards(
        '```json\n{"cards":[{"front":"A","back":"B"}]}\n```',
      );
      expect(cards, hasLength(1));
    });

    test('unwraps a bare fence', () {
      final cards =
          parseFlashcards('```\n{"cards":[{"front":"A","back":"B"}]}\n```');
      expect(cards, hasLength(1));
    });

    test('ignores prose before and after the JSON', () {
      final cards = parseFlashcards(
        'Sure! Here are your cards:\n'
        '{"cards":[{"front":"A","back":"B"}]}\n'
        'Let me know if you want more.',
      );
      expect(cards, hasLength(1));
    });

    test('drops entries missing a front or a back, keeping the rest', () {
      final cards = parseFlashcards('''
        {"cards":[
          {"front":"Good","back":"Kept"},
          {"front":"","back":"No front"},
          {"front":"No back","back":"  "},
          {"back":"Front absent entirely"},
          {"front":"Also good","back":"Kept too"}
        ]}
      ''');
      expect(cards.map((c) => c.front), ['Good', 'Also good']);
    });

    test('drops a card whose front restates its back', () {
      // The classic glossary failure: "Osmosis" / "osmosis".
      final cards = parseFlashcards(
        '{"cards":[{"front":"Osmosis","back":"osmosis"},'
        '{"front":"Real","back":"A real answer"}]}',
      );
      expect(cards.map((c) => c.front), ['Real']);
    });

    test('de-duplicates fronts, ignoring case and spacing', () {
      final cards = parseFlashcards('''
        {"cards":[
          {"front":"What is ATP?","back":"Energy currency"},
          {"front":"what is   atp?","back":"Energy currency"},
          {"front":"Distinct","back":"Kept"}
        ]}
      ''');
      expect(cards, hasLength(2));
    });

    test('accepts a page number sent as a string', () {
      final cards = parseFlashcards(
        '{"cards":[{"front":"A","back":"B","page":"12"}]}',
      );
      expect(cards.single.sourcePage, 12);
    });

    test('treats a zero or negative page as absent', () {
      final cards = parseFlashcards(
        '{"cards":[{"front":"A","back":"B","page":0}]}',
      );
      expect(cards.single.sourcePage, isNull);
    });

    test('treats an empty hint as no hint', () {
      final cards = parseFlashcards(
        '{"cards":[{"front":"A","back":"B","hint":"   "}]}',
      );
      expect(cards.single.hint, isNull);
    });

    test('returns nothing for junk rather than throwing', () {
      expect(parseFlashcards('I cannot help with that.'), isEmpty);
      expect(parseFlashcards(''), isEmpty);
      expect(parseFlashcards('{'), isEmpty);
      expect(parseFlashcards('{"cards":"not a list"}'), isEmpty);
    });

    test('caps a runaway reply', () {
      final many = List.generate(
        500,
        (i) => '{"front":"Q$i","back":"A$i"}',
      ).join(',');
      expect(
        parseFlashcards('{"cards":[$many]}'),
        hasLength(kMaxCardsPerGeneration),
      );
    });
  });

  group('compactPages', () {
    test('drops empty pages', () {
      final pages = compactPages([
        (page: 1, text: '   '),
        (page: 2, text: 'Real content'),
      ]);
      expect(pages.map((p) => p.page), [2]);
    });

    test('stops at the character budget instead of truncating a page', () {
      // Half a sentence makes a card with a cut-off answer, which is worse
      // than one page less coverage.
      final pages = compactPages(
        [
          (page: 1, text: 'a' * 60),
          (page: 2, text: 'b' * 60),
          (page: 3, text: 'c' * 60),
        ],
        maxChars: 130,
      );
      expect(pages.map((p) => p.page), [1, 2]);
      expect(pages.every((p) => p.text.length == 60), isTrue);
    });

    test('an all-empty document compacts to nothing', () {
      expect(compactPages([(page: 1, text: '')]), isEmpty);
    });
  });

  group('buildFlashcardPrompt', () {
    test('asks for the requested count and names the pages', () {
      final prompt = buildFlashcardPrompt(
        [(page: 7, text: 'Cells have membranes.')],
        count: 30,
      );
      expect(prompt, contains('exactly 30 cards'));
      expect(prompt, contains('--- page 7 ---'));
      expect(prompt, contains('Cells have membranes.'));
    });

    test('demands bare JSON, since prose is what breaks the parse', () {
      final prompt = buildFlashcardPrompt(const [], count: 10);
      expect(prompt, contains('JSON only'));
      expect(prompt, contains('no code fence'));
    });

    test('carries extra instructions through', () {
      final prompt = buildFlashcardPrompt(
        const [],
        count: 10,
        additionalInstructions: 'Focus on the Krebs cycle.',
      );
      expect(prompt, contains('Focus on the Krebs cycle.'));
    });

    test('omits the instructions block when there is nothing to add', () {
      final prompt =
          buildFlashcardPrompt(const [], count: 10, additionalInstructions: '  ');
      expect(prompt, isNot(contains('\n\n\n')));
    });
  });
}
