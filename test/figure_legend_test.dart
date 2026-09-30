import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/editor/quiz/figure_legend.dart';
import 'package:notably/features/editor/quiz/quiz_align.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';
import 'package:notably/features/editor/search/pdf_text_line.dart';

PdfTextLine line(String text, double x, double y, {double w = 0.02}) =>
    PdfTextLine(text: text, x: x, y: y, w: w, h: 0.012);

/// The shape of a real plate: callout numbers up the margins on leader lines,
/// and a key underneath that decodes them. Taken from a cell-structure figure
/// — including its long descriptive entries and its repeated term, both of
/// which are there to be skipped.
List<PdfTextLine> cellPlate() => [
      // Callouts, right-hand column.
      line('1', 0.84, 0.10),
      line('2', 0.84, 0.18),
      line('3', 0.84, 0.29),
      line('7', 0.84, 0.50),
      line('9', 0.84, 0.59),
      // Callouts, left-hand column.
      line('12', 0.10, 0.49),
      line('14', 0.09, 0.19),
      line('15', 0.41, 0.07),
      // The key.
      line('Fig. 2. Ultramicroscopic structure of the cell.', 0.10, 0.83,
          w: 0.60),
      line('1 — cytolemma (cell membrane); 2 — pinocytotic vesicles;', 0.09,
          0.86, w: 0.80),
      line('3 — cytocenter; 7 — nucleus; 9 — nucleus; 12 — mitochondrion;',
          0.09, 0.88, w: 0.80),
      line('14 — phagocytozes; 15 — connection between the cytolemma and',
          0.09, 0.90, w: 0.80),
      line('membranes of endoplasmic reticulum.', 0.09, 0.92, w: 0.55),
    ];

const artwork = QuizHighlight(x: 0.12, y: 0.08, w: 0.70, h: 0.70);

void main() {
  setUpAll(() async {
    await loadQuizStopWords(
      contents: File(kQuizStopWordsAsset).readAsStringSync(),
    );
  });

  group('parseFigureLegend', () {
    test('reads the key, across the lines it wrapped onto', () {
      final legend = parseFigureLegend(cellPlate());
      expect(legend[1], 'cytolemma (cell membrane)');
      expect(legend[3], 'cytocenter');
      expect(legend[12], 'mitochondrion');
      // Wrapped across two lines, and still one entry.
      expect(legend[15], contains('membranes of endoplasmic reticulum'));
    });

    test('is not fooled by ordinary prose', () {
      final prose = [
        line('The cytolemma also performs the function of reception. It is',
            0.10, 0.40, w: 0.80),
        line('able to recognize chemical substances — and physical factors.',
            0.10, 0.42, w: 0.80),
      ];
      expect(parseFigureLegend(prose), isEmpty);
    });

    test('needs several entries before it believes it found a key', () {
      final two = [line('1 — aorta; 2 — vena cava', 0.10, 0.90, w: 0.40)];
      expect(parseFigureLegend(two), isEmpty);
    });
  });

  group('calloutsInside', () {
    test('finds the numbers on and around the artwork', () {
      final callouts = calloutsInside(artwork, cellPlate());
      expect([for (final c in callouts) c.number], [1, 2, 3, 7, 9, 12, 14, 15]);
    });

    test('leaves the key alone — those digits are not callouts', () {
      final callouts = calloutsInside(artwork, cellPlate());
      // Every callout sits above the caption.
      expect(callouts.every((c) => c.box.y < 0.80), isTrue);
    });

    test('ignores a page number in the running foot', () {
      final page = [
        line('1', 0.50, 0.30),
        line('2', 0.55, 0.35),
        line('110', 0.48, 0.97),
      ];
      final callouts = calloutsInside(
        const QuizHighlight(x: 0.1, y: 0.1, w: 0.8, h: 0.8),
        page,
      );
      expect([for (final c in callouts) c.number], [1, 2]);
    });
  });

  group('identificationFromLegend', () {
    List<QuizQuestion> build() {
      final lines = cellPlate();
      final callouts = calloutsInside(artwork, lines);
      return identificationFromLegend(
        13,
        callouts,
        parseFigureLegend(lines),
        region: calloutRegion(artwork, callouts),
        max: 20,
      );
    }

    test('asks about the number the book printed, and takes its term', () {
      final questions = build();
      final three = questions.firstWhere((q) => q.prompt.contains(' 3 '));
      expect(three.acceptedAnswer, 'cytocenter');
      expect(three.kind, QuizKind.identification);
    });

    test('rings the callout instead of covering it', () {
      final q = build().first;
      final figure = q.figure!;
      expect(figure.mark, isNotNull);
      expect(figure.target, figure.mark);
      // Covering the digit would leave an unmarked drawing and no question.
      expect(figure.erase, isEmpty);
    });

    test('skips an entry too long to be typed as an answer', () {
      // 15 is "connection between the cytolemma and membranes of…".
      expect(build().any((q) => q.prompt.contains(' 15 ')), isFalse);
    });

    test('skips a term the key uses twice, which cannot be marked fairly', () {
      // The book labels both 7 and 9 "nucleus".
      final prompts = [for (final q in build()) q.prompt];
      expect(prompts.any((p) => p.contains(' 7 ')), isFalse);
      expect(prompts.any((p) => p.contains(' 9 ')), isFalse);
    });

    test('skips a callout the key never explains', () {
      final lines = cellPlate()..add(line('8', 0.84, 0.55));
      final callouts = calloutsInside(artwork, lines);
      final questions = identificationFromLegend(
        13,
        callouts,
        parseFigureLegend(lines),
        region: artwork,
      );
      expect(questions.any((q) => q.prompt.contains(' 8 ')), isFalse);
    });

    test('the crop takes in the callouts, not just the drawing', () {
      final lines = cellPlate();
      final callouts = calloutsInside(artwork, lines);
      final crop = calloutRegion(artwork, callouts);
      expect(crop.x, lessThanOrEqualTo(0.09));
      expect(crop.x + crop.w, greaterThanOrEqualTo(0.86));
      // And stops above the key, so the answers are not on screen.
      expect(crop.y + crop.h, lessThan(0.83));
    });

    test('survives a round trip through history', () {
      final q = build().first;
      final parsed = QuizQuestion.fromJson(q.toJson());
      expect(parsed.figure?.mark?.x, closeTo(q.figure!.mark!.x, 0.0001));
      expect(parsed.acceptedAnswer, q.acceptedAnswer);
    });
  });

  group('calloutForAnswer', () {
    test('puts the marker on the number the book printed', () {
      final lines = cellPlate();
      final box = calloutForAnswer('mitochondrion', lines, const [artwork]);
      // 12 is mitochondrion in this plate's key, and 12 sits on the left.
      expect(box, isNotNull);
      expect(box!.x, closeTo(0.10, 0.01));
      expect(box.y, closeTo(0.49, 0.01));
    });

    test('matches through case, punctuation and a bracketed aside', () {
      final lines = cellPlate();
      // The key reads "cytolemma (cell membrane)".
      expect(calloutForAnswer('Cytolemma', lines, const [artwork]), isNotNull);
      expect(calloutForAnswer('cytolemma.', lines, const [artwork]), isNotNull);
    });

    test('refuses a name the key uses twice', () {
      // 7 and 9 are both "nucleus": pointing at either would mark a student
      // wrong for answering about the other.
      expect(calloutForAnswer('nucleus', cellPlate(), const [artwork]), isNull);
    });

    test('refuses a near miss rather than guessing', () {
      expect(
        calloutForAnswer('mitochondria', cellPlate(), const [artwork]),
        isNull,
      );
      expect(
        calloutForAnswer('optic canal', cellPlate(), const [artwork]),
        isNull,
      );
    });

    test('has nothing to offer on a page with no key', () {
      final prose = [
        line('The cytolemma performs the function of reception and is', 0.1,
            0.4, w: 0.8),
      ];
      expect(calloutForAnswer('cytolemma', prose, const [artwork]), isNull);
    });

    test('ignores an answer that is empty or punctuation', () {
      expect(calloutForAnswer('', cellPlate(), const [artwork]), isNull);
      expect(calloutForAnswer('  —  ', cellPlate(), const [artwork]), isNull);
    });
  });
}
