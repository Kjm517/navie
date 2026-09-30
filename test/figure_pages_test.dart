import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/editor/quiz/figure_pages.dart';

/// The bug behind this: choosing "All pages" on a long atlas reported no
/// diagrams, while a hand-picked range of the same book was full of them. An
/// even sample of a 900-page book is every ninth page, and plates do not sit
/// every ninth page.
void main() {
  group('looksLikeFigurePage', () {
    test('a caption gives the page away', () {
      expect(looksLikeFigurePage('Fig. 46. Human cranium. Lateral aspect.'),
          isTrue);
      expect(looksLikeFigurePage('Figure 7-2 The cardiac cycle'), isTrue);
      expect(looksLikeFigurePage('Plate 12 Superficial muscles'), isTrue);
    });

    test('so does a key, once there is more than one entry', () {
      expect(
        looksLikeFigurePage('1 — parietal bone; 2 — coronal suture; '
            '3 — frontal tuber'),
        isTrue,
      );
      // A lone dash-and-number is a page range in a footnote.
      expect(looksLikeFigurePage('see pages 5 — 9 for the full account'),
          isFalse);
    });

    test('ordinary prose does not', () {
      expect(
        looksLikeFigurePage(
          'The parietal bone forms the upper lateral sides of the cranial '
          'vault and articulates with neighbouring bones along sutures.',
        ),
        isFalse,
      );
      expect(looksLikeFigurePage(''), isFalse);
      expect(looksLikeFigurePage(null), isFalse);
    });
  });

  group('chooseQuizPages', () {
    final book = {for (var i = 0; i < 900; i++) i};

    test('a short document is taken whole', () {
      final short = {for (var i = 0; i < 40; i++) i};
      expect(chooseQuizPages(all: short, cap: 100), short);
    });

    test('without identification it is the old even spread', () {
      final chosen = chooseQuizPages(all: book, cap: 100);
      expect(chosen, hasLength(100));
      expect(chosen.contains(0), isTrue);
      expect(chosen.contains(899), isTrue);
    });

    test('an identification quiz reads the plates, not every ninth page', () {
      final plates = {84, 95, 110, 160, 205, 260, 301, 355, 400};
      final chosen = chooseQuizPages(
        all: book,
        cap: 100,
        figurePages: plates,
        wantsIdentification: true,
        identificationOnly: true,
      );
      for (final plate in plates) {
        expect(chosen, contains(plate), reason: 'plate $plate must be read');
      }
    });

    test('a mixed quiz still ranges over the whole book', () {
      final plates = {for (var i = 80; i < 200; i++) i};
      final chosen = chooseQuizPages(
        all: book,
        cap: 100,
        figurePages: plates,
        wantsIdentification: true,
      );
      expect(chosen, hasLength(100));
      // Pages from outside the illustrated chapter survive, or every written
      // question would come from the same forty pages.
      expect(chosen.where((p) => p > 400), isNotEmpty);
    });

    test('falls back cleanly when nothing announced a figure', () {
      final chosen = chooseQuizPages(
        all: book,
        cap: 100,
        wantsIdentification: true,
      );
      expect(chosen, hasLength(100));
    });

    test('never returns more than the cap', () {
      final chosen = chooseQuizPages(
        all: book,
        cap: 20,
        figurePages: {for (var i = 0; i < 500; i++) i},
        wantsIdentification: true,
      );
      expect(chosen.length, lessThanOrEqualTo(20));
    });
  });
}
