import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/ai/gemini_service.dart' show QuizSourcePage;
import 'package:notably/features/editor/quiz/figure_finder.dart';
import 'package:notably/features/editor/quiz/figure_labels.dart';
import 'package:notably/features/editor/search/pdf_text_line.dart';
import 'package:notably/features/editor/quiz/identification_art.dart';
import 'package:notably/features/editor/quiz/identification_grading.dart';
import 'package:notably/features/editor/quiz/quiz_distribution.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';

IdentificationTarget target(
  String id,
  String answer,
  IdRegion region, {
  List<String> synonyms = const [],
  int marker = 0,
}) =>
    IdentificationTarget(
      id: id,
      answer: answer,
      region: region,
      synonyms: synonyms,
      marker: marker,
    );

IdentificationItem item({
  IdentificationMode mode = IdentificationMode.markers,
  List<IdentificationTarget>? targets,
  List<String>? asked,
  IdentificationStatus status = IdentificationStatus.verified,
}) {
  final t = targets ??
      [
        target('a', 'Nucleus', const IdRect(x: 0.1, y: 0.1, w: 0.2, h: 0.2), marker: 1),
        target('b', 'Mitochondrion', const IdCircle(cx: 0.7, cy: 0.3, r: 0.08), marker: 2),
        target(
          'c',
          'Golgi apparatus',
          const IdPolygon([(x: 0.4, y: 0.6), (x: 0.6, y: 0.6), (x: 0.5, y: 0.9)]),
          marker: 3,
        ),
      ];
  return IdentificationItem(
    mode: mode,
    image: const IdentificationImage(
      kind: IdentificationImageKind.pdfFigure,
      pageIndex: 4,
      crop: [0.1, 0.2, 0.6, 0.5],
    ),
    targets: t,
    asked: asked ?? [for (final x in t) x.id],
    status: status,
  );
}

QuizQuestion question(QuizKind kind, String prompt) => QuizQuestion(
      kind: kind,
      prompt: prompt,
      choices: const [],
      correctIndex: 0,
      acceptedAnswer: 'x',
      explanation: '',
      pageIndex: 0,
    );

void main() {
  group('allocateKinds: the requested total stays exact', () {
    test('splits evenly with the remainder to earlier kinds', () {
      final q = allocateKinds(25, {
        QuizKind.identification,
        QuizKind.multipleChoice,
        QuizKind.trueFalse,
      });
      expect(q.values.fold<int>(0, (a, b) => a + b), 25);
      expect(q[QuizKind.multipleChoice], 9);
      expect(q[QuizKind.trueFalse], 8);
      expect(q[QuizKind.identification], 8);
    });

    test('every count from 1 to 100 sums exactly, for every mix', () {
      final kinds = QuizKind.values;
      for (var mask = 1; mask < (1 << kinds.length); mask++) {
        final chosen = {
          for (var i = 0; i < kinds.length; i++)
            if (mask & (1 << i) != 0) kinds[i],
        };
        for (final count in [1, 7, 20, 25, 50, 100]) {
          final q = allocateKinds(count, chosen);
          expect(q.values.fold<int>(0, (a, b) => a + b), count,
              reason: '$chosen x $count');
          final spread = q.values.reduce(max) - q.values.reduce(min);
          expect(spread, lessThanOrEqualTo(1));
        }
      }
    });

    test('a short kind hands its places to the others', () {
      final q = allocateKinds(20, {QuizKind.identification, QuizKind.multipleChoice});
      expect(shiftQuota(q, QuizKind.identification, 6), 0);
      expect(q[QuizKind.identification], 4);
      expect(q[QuizKind.multipleChoice], 16);
    });

    test('a sole kind cannot hand places away', () {
      final q = allocateKinds(10, {QuizKind.identification});
      expect(shiftQuota(q, QuizKind.identification, 4), 4);
      expect(q[QuizKind.identification], 10);
    });
  });

  group('fillQuotas', () {
    List<QuizQuestion> pool(QuizKind kind, int n) =>
        [for (var i = 0; i < n; i++) question(kind, '${kind.name} $i')];

    test('exact count with mixed kinds, interleaved', () {
      final out = fillQuotas(
        total: 10,
        quotas: {QuizKind.multipleChoice: 5, QuizKind.identification: 5},
        pools: {
          QuizKind.multipleChoice: pool(QuizKind.multipleChoice, 8),
          QuizKind.identification: pool(QuizKind.identification, 8),
        },
      );
      expect(out, hasLength(10));
      expect(out.where((q) => q.kind == QuizKind.identification), hasLength(5));
      // Alternates rather than running one block then the other.
      expect(out[0].kind, isNot(out[1].kind));
    });

    test('backfills a shortfall from other kinds so the total holds', () {
      final out = fillQuotas(
        total: 10,
        quotas: {QuizKind.multipleChoice: 5, QuizKind.identification: 5},
        pools: {
          QuizKind.multipleChoice: pool(QuizKind.multipleChoice, 9),
          QuizKind.identification: pool(QuizKind.identification, 2),
        },
      );
      expect(out, hasLength(10));
      expect(out.where((q) => q.kind == QuizKind.identification), hasLength(2));
    });

    test('returns fewer only when every pool together is short', () {
      final out = fillQuotas(
        total: 10,
        quotas: {QuizKind.trueFalse: 10},
        pools: {QuizKind.trueFalse: pool(QuizKind.trueFalse, 3)},
      );
      expect(out, hasLength(3));
    });
  });

  group('regions survive any resize', () {
    test('a rect hit is the same in any display size', () {
      const r = IdRect(x: 0.2, y: 0.3, w: 0.1, h: 0.1);
      for (final size in [(w: 320.0, h: 240.0), (w: 1600.0, h: 1200.0)]) {
        // A tap at the region's centre, in that view's pixels, normalised back.
        final px = 0.25 * size.w, py = 0.35 * size.h;
        expect(r.hit(px / size.w, py / size.h, aspect: size.w / size.h), isTrue);
      }
    });

    test('a circle stays round on a wide image', () {
      const c = IdCircle(cx: 0.5, cy: 0.5, r: 0.1);
      // aspect 2: y spans half as many width units, so 0.1 width units down is
      // 0.2 in normalised y.
      expect(c.hit(0.5, 0.69, aspect: 2), isTrue);
      expect(c.hit(0.5, 0.75, aspect: 2), isFalse);
      expect(c.hit(0.59, 0.5, aspect: 2), isTrue);
    });

    test('polygon ray casting and edge tolerance', () {
      const p = IdPolygon([(x: 0.4, y: 0.6), (x: 0.6, y: 0.6), (x: 0.5, y: 0.9)]);
      expect(p.hit(0.5, 0.7), isTrue);
      expect(p.hit(0.3, 0.7), isFalse);
      expect(p.hit(0.5, 0.58), isFalse);
      expect(p.hit(0.5, 0.58, tolerance: 0.03), isTrue);
    });

    test('regions round-trip through JSON', () {
      for (final r in <IdRegion>[
        const IdRect(x: 0.1, y: 0.2, w: 0.3, h: 0.4),
        const IdCircle(cx: 0.5, cy: 0.5, r: 0.1),
        const IdPolygon([(x: 0.1, y: 0.1), (x: 0.2, y: 0.1), (x: 0.15, y: 0.3)]),
      ]) {
        final back = IdRegion.tryParse(jsonDecode(jsonEncode(r.toJson())));
        expect(back, isNotNull);
        expect(back!.toJson(), r.toJson());
      }
    });
  });

  group('hotspot hit-testing', () {
    test('a tap within tolerance counts', () {
      final i = item(mode: IdentificationMode.hotspot);
      final nucleus = i.targetById('a')!;
      expect(gradeTap(i, nucleus, 0.2, 0.2), isTrue);
      expect(gradeTap(i, nucleus, 0.31, 0.2), isTrue); // 1% outside, 3% slack
      expect(gradeTap(i, nucleus, 0.5, 0.5), isFalse);
    });

    test('slack never reaches into a neighbouring part', () {
      final i = item(
        mode: IdentificationMode.hotspot,
        targets: [
          target('a', 'Left', const IdRect(x: 0.1, y: 0.1, w: 0.2, h: 0.2)),
          target('b', 'Right', const IdRect(x: 0.31, y: 0.1, w: 0.2, h: 0.2)),
        ],
      );
      // Inside Right, within Left's tolerance: belongs to Right.
      expect(gradeTap(i, i.targetById('a')!, 0.315, 0.2), isFalse);
      expect(gradeTap(i, i.targetById('b')!, 0.315, 0.2), isTrue);
    });
  });

  group('overlap and ambiguity flagging', () {
    test('clean parts pass', () {
      expect(identificationIssues(item().targets), isEmpty);
    });

    test('overlapping parts are flagged', () {
      final issues = identificationIssues([
        target('a', 'Nucleus', const IdRect(x: 0.1, y: 0.1, w: 0.2, h: 0.2)),
        target('b', 'Nucleolus', const IdRect(x: 0.15, y: 0.15, w: 0.1, h: 0.1)),
      ]);
      expect(issues.join(' '), contains('overlap'));
    });

    test('the same answer twice is flagged', () {
      final issues = identificationIssues([
        target('a', 'Ribosome', const IdRect(x: 0.1, y: 0.1, w: 0.1, h: 0.1)),
        target('b', 'ribosome', const IdRect(x: 0.6, y: 0.6, w: 0.1, h: 0.1)),
      ]);
      expect(issues.join(' '), contains('twice'));
    });
  });

  group('marker mapping', () {
    test('shuffled numbers never change which answer a part has', () {
      final original = item();
      final shuffled = original.withShuffledMarkers(Random(3));
      expect(
        shuffled.targets.map((t) => t.marker).toSet(),
        {1, 2, 3},
      );
      for (final t in original.targets) {
        expect(shuffled.targetById(t.id)!.answer, t.answer);
        expect(shuffled.targetById(t.id)!.region.toJson(), t.region.toJson());
      }
    });

    test('a retake reshuffles markers and keeps the item', () {
      final q = QuizQuestion(
        kind: QuizKind.identification,
        prompt: 'Name the numbered parts.',
        choices: const [],
        correctIndex: 0,
        acceptedAnswer: 'Nucleus',
        explanation: '',
        pageIndex: 4,
        ident: item(),
      );
      final retake = reshuffleQuiz([q], random: Random(1)).single;
      expect(retake.ident, isNotNull);
      expect(retake.ident!.targets.map((t) => t.answer),
          q.ident!.targets.map((t) => t.answer));
      // A controlled permutation: the retake's first use of the generator is
      // the marker shuffle, so the same seed gives the expected mapping. It
      // must differ from the original, or the retake did not renumber.
      final expected = item().withShuffledMarkers(Random(1));
      final markers = {for (final t in retake.ident!.targets) t.id: t.marker};
      expect(markers, {for (final t in expected.targets) t.id: t.marker});
      expect(markers, isNot({'a': 1, 'b': 2, 'c': 3}));
    });

    test('asked parts take the low numbers, so the figure has no gaps', () {
      final i = item(asked: ['a', 'c']);
      for (var seed = 0; seed < 8; seed++) {
        final s = i.withShuffledMarkers(Random(seed));
        expect({s.targetById('a')!.marker, s.targetById('c')!.marker}, {1, 2});
        expect(s.targetById('b')!.marker, 3);
      }
      final plan = IdentificationPaintPlan.forItem(i, revealed: false);
      expect(plan.markers.map((m) => m.number).toSet(), {1, 3});
    });
  });

  group('written grading', () {
    final nucleus = target('a', 'Nucleus', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
    final golgi = target(
      'c',
      'Golgi apparatus',
      const IdRect(x: 0, y: 0, w: 0.1, h: 0.1),
      synonyms: ['Golgi body', 'Golgi complex'],
    );
    final er = target('e', 'Endoplasmic reticulum (ER)', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));

    test('exact, case and article insensitive', () {
      expect(gradeWrittenTarget('the nucleus', nucleus), GradeVerdict.correct);
      expect(gradeWrittenTarget('NUCLEUS', nucleus), GradeVerdict.correct);
    });

    test('synonyms and printed abbreviations', () {
      expect(gradeWrittenTarget('golgi body', golgi), GradeVerdict.correct);
      expect(gradeWrittenTarget('ER', er), GradeVerdict.correct);
      expect(gradeWrittenTarget('endoplasmic reticulum', er), GradeVerdict.correct);
    });

    test('letters outside a-z still tell parts apart', () {
      final alpha = target('al', 'α cells', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('β cells', alpha), GradeVerdict.incorrect);
      expect(gradeWrittenTarget('α cell', alpha), GradeVerdict.correct);
      expect(normalizeAnswer('arteries'), 'artery');
      expect(normalizeAnswer('Vertebrae'), 'vertebra');
      expect(normalizeAnswer('Gólgi body'), 'golgi body');
    });

    test('a pasted wall of text is ruled out without an edit matrix', () {
      final long = 'x' * 100000;
      expect(gradeWrittenTarget(long, nucleus), GradeVerdict.incorrect);
    });

    test('plurals and word order', () {
      final ribosome = target('r', 'Ribosomes', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('ribosome', ribosome), GradeVerdict.correct);
      expect(gradeWrittenTarget('apparatus golgi', golgi), GradeVerdict.correct);
    });

    test('a small slip is forgiven on a long word, not a short one', () {
      expect(gradeWrittenTarget('mitocondrion',
          target('m', 'Mitochondrion', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1))),
          GradeVerdict.correct);
      final vein = target('v', 'Vein', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('vain', vein), GradeVerdict.incorrect);
    });

    test('a slip that names a different structure is wrong', () {
      final ileum = target('i', 'Ileum', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('ilium', ileum), GradeVerdict.incorrect);
      final abduction = target('ab', 'Abduction', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('adduction', abduction), GradeVerdict.incorrect);
    });

    test('naming another part on the same picture is wrong', () {
      expect(
        gradeWrittenTarget('nucleolus', nucleus, otherAnswers: ['Nucleolus']),
        GradeVerdict.incorrect,
      );
    });

    test('a merely related answer is not accepted', () {
      final membrane = target('m', 'Cell membrane', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('cell', membrane), GradeVerdict.incorrect);
      expect(gradeWrittenTarget('nuclear membrane', membrane), GradeVerdict.incorrect);
    });

    test('a dropped generic head is undecided, so the model is asked', () {
      final noSynonyms = target('g', 'Golgi apparatus', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('Golgi', noSynonyms), GradeVerdict.undecided);
    });

    test('an empty answer is wrong', () {
      expect(gradeWrittenTarget('   ', nucleus), GradeVerdict.incorrect);
    });

    test('the model verdict parser never awards a mark on doubt', () {
      expect(parseSemanticGrade('{"correct": true}'), isTrue);
      expect(parseSemanticGrade('Sure! {"correct": false}'), isFalse);
      expect(parseSemanticGrade('yes'), isFalse);
      expect(parseSemanticGrade('{"correct": "yes"}'), isFalse);
    });

    test('parts are graded independently for partial credit', () {
      expect(partialScore([true, false, true, true]), 0.75);
      expect(partialScore(const []), 0);
    });
  });

  group('no leakage before submission', () {
    test('markers and written show numbers, never answers', () {
      for (final mode in [IdentificationMode.markers, IdentificationMode.written]) {
        final plan = IdentificationPaintPlan.forItem(item(mode: mode), revealed: false);
        expect(plan.labels, isEmpty);
        expect(plan.answerRegions, isEmpty);
        expect(plan.markers.map((m) => m.number).toSet(), {1, 2, 3});
      }
    });

    test('a hotspot item points at nothing until answered', () {
      final i = item(mode: IdentificationMode.hotspot, asked: ['a']);
      final before = IdentificationPaintPlan.forItem(i, revealed: false);
      expect(before.markers, isEmpty);
      expect(before.answerRegions, isEmpty);
      expect(before.labels, isEmpty);
      final after = IdentificationPaintPlan.forItem(i, revealed: true);
      expect(after.answerRegions, hasLength(1));
      expect(after.labels.single.text, 'Nucleus');
    });

    test('an unverified or flagged picture is never publishable', () {
      expect(item().publishable, isTrue);
      expect(item(status: IdentificationStatus.unverified).publishable, isFalse);
      expect(item(status: IdentificationStatus.flagged).publishable, isFalse);
    });
  });

  group('history compatibility', () {
    test('an item round-trips through the question JSON', () {
      final q = QuizQuestion(
        kind: QuizKind.identification,
        prompt: 'Name the numbered parts.',
        choices: const [],
        correctIndex: 0,
        acceptedAnswer: 'Nucleus',
        explanation: '',
        pageIndex: 4,
        ident: item(),
      );
      final back = QuizQuestion.fromJson(jsonDecode(jsonEncode(q.toJson())));
      expect(back.ident, isNotNull);
      expect(back.ident!.mode, IdentificationMode.markers);
      expect(back.ident!.targets, hasLength(3));
      expect(back.ident!.targets[1].region, isA<IdCircle>());
    });

    test('old questions and answers still parse', () {
      final old = QuizQuestion.fromJson({
        'kind': 'identification',
        'prompt': 'What is labelled 1 on this figure?',
        'acceptedAnswer': 'Femur',
        'pageIndex': 2,
      });
      expect(old.ident, isNull);
      final answer = QuizAnswer.fromJson({'written': 'femur', 'correct': true});
      expect(answer.points, 1);
      expect(answer.parts, isEmpty);
    });

    test('an unknown review status reads as unverified, not verified', () {
      final json = item().toJson()..['status'] = 'approvedByMagic';
      expect(IdentificationItem.tryParse(json)!.status,
          IdentificationStatus.unverified);
    });

    test('copyWith keeps the figure and the identification item', () {
      final q = QuizQuestion(
        kind: QuizKind.identification,
        prompt: 'What is labelled 1?',
        choices: const [],
        correctIndex: 0,
        acceptedAnswer: 'Femur',
        explanation: '',
        pageIndex: 2,
        figure: const QuizFigure(
          region: QuizHighlight(x: 0, y: 0, w: 1, h: 1),
          erase: [QuizHighlight(x: 0.1, y: 0.1, w: 0.1, h: 0.05)],
          targetIndex: 0,
        ),
        ident: item(),
      );
      final moved = q.copyWith(pageIndex: 5);
      expect(moved.figure, isNotNull);
      expect(moved.ident, isNotNull);
    });

    test('a partial answer is worth its score', () {
      const a = QuizAnswer(
        choiceIndex: null,
        written: null,
        correct: false,
        score: 0.5,
        parts: [
          QuizPartAnswer(targetId: 'a', correct: true, written: 'nucleus'),
          QuizPartAnswer(targetId: 'b', correct: false, written: 'ribosome'),
        ],
      );
      final back = QuizAnswer.fromJson(jsonDecode(jsonEncode(a.toJson())));
      expect(back.points, 0.5);
      expect(back.parts.first.written, 'nucleus');
    });
  });

  group('building items from a PDF figure', () {
    const crop = QuizHighlight(x: 0.2, y: 0.2, w: 0.5, h: 0.5);
    final labels = [
      const FigureLabel(text: 'Femur', box: QuizHighlight(x: 0.25, y: 0.25, w: 0.05, h: 0.02)),
      const FigureLabel(text: 'Tibia', box: QuizHighlight(x: 0.4, y: 0.5, w: 0.05, h: 0.02)),
      const FigureLabel(text: 'Patella', box: QuizHighlight(x: 0.6, y: 0.35, w: 0.06, h: 0.02)),
    ];

    test('written mode asks one part per question and covers every label', () {
      final qs = identificationItemsFromLabels(
        3, labels, mode: IdentificationMode.written, region: crop);
      expect(qs, hasLength(3));
      for (final q in qs) {
        expect(q.ident!.asked, hasLength(1));
        expect(q.ident!.image.covers, hasLength(3));
        expect(q.ident!.publishable, isTrue);
        // Older app versions still get a blanked figure.
        expect(q.figure, isNotNull);
      }
    });

    test('regions live in the crop, not the page', () {
      final q = identificationItemsFromLabels(
        3, labels, mode: IdentificationMode.written, region: crop).first;
      final b = q.ident!.targets.first.region.bounds;
      expect(b.left, closeTo((0.25 - 0.004 - 0.2) / 0.5, 1e-9));
      expect(b.right, lessThanOrEqualTo(1));
    });

    test('markers mode is one question for the whole figure', () {
      final qs = identificationItemsFromLabels(
        3, labels, mode: IdentificationMode.markers, region: crop);
      expect(qs, hasLength(1));
      expect(qs.single.ident!.asked, hasLength(3));
    });

    test('hotspot mode never names a printed position before answering', () {
      final qs = identificationItemsFromLabels(
        3, labels, mode: IdentificationMode.hotspot, region: crop);
      expect(qs, hasLength(1));
      final plan = IdentificationPaintPlan.forItem(qs.single.ident!, revealed: false);
      expect(plan.markers, isEmpty);
      expect(plan.answerRegions, isEmpty);
    });

    test('a duplicated label is dropped, not asked twice', () {
      final qs = identificationItemsFromLabels(
        3,
        [...labels, const FigureLabel(text: 'femur', box: QuizHighlight(x: 0.3, y: 0.6, w: 0.05, h: 0.02))],
        mode: IdentificationMode.written,
        region: crop,
      );
      expect(qs, hasLength(3));
    });
  });

  group('grading a draft', () {
    test('markers parts are graded independently', () {
      final i = item(asked: ['a', 'b', 'c']);
      final draft = IdentificationDraft()
        ..written['a'] = 'nucleus'
        ..written['b'] = 'ribosome'
        ..written['c'] = 'Golgi apparatus';
      final graded = gradeDraft(i, draft);
      final answer = answerFromParts(graded.parts);
      expect(answer.correct, isFalse);
      expect(answer.points, closeTo(2 / 3, 1e-9));
    });

    test('hotspot taps answer the asked parts in turn', () {
      final i = item(mode: IdentificationMode.hotspot, asked: ['a', 'b']);
      final draft = IdentificationDraft()
        ..taps.add((x: 0.2, y: 0.2))
        ..taps.add((x: 0.2, y: 0.2));
      final answer = answerFromParts(gradeDraft(i, draft).parts);
      expect(answer.parts.map((p) => p.correct), [true, false]);
      expect(answer.points, 0.5);
    });

    test('an undecided part is wrong until the model says otherwise', () {
      final i = item(asked: ['c']);
      final draft = IdentificationDraft()..written['c'] = 'Golgi';
      final graded = gradeDraft(i, draft);
      expect(graded.undecided, ['c']);
      expect(answerFromParts(graded.parts).correct, isFalse);
      final settled = settleUndecided(graded.parts, {'c'});
      expect(answerFromParts(settled).correct, isTrue);
    });

    test('a single-part answer has no fractional score', () {
      final i = item(asked: ['a']);
      final draft = IdentificationDraft()..written['a'] = 'Nucleus';
      final answer = answerFromParts(gradeDraft(i, draft).parts);
      expect(answer.score, isNull);
      expect(answer.points, 1);
    });
  });

  group('generated diagrams', () {
    const pages = [
      QuizSourcePage(
        pageIndex: 2,
        text: 'The animal cell has a nucleus, mitochondria and a cell membrane. '
            'The Golgi apparatus packages proteins.',
      ),
    ];

    test('a part the document never names is dropped', () {
      final plan = parseArtPlan(
        'Here you go: [{"concept":"an animal cell","pageIndex":2,"parts":['
        '{"answer":"Nucleus","synonyms":[]},'
        '{"answer":"Mitochondria","synonyms":["mitochondrion"]},'
        '{"answer":"Centriole","synonyms":[]}]}]',
        pages,
      );
      expect(plan, hasLength(1));
      expect(plan.single.parts.map((p) => p.answer), ['Nucleus', 'Mitochondria']);
    });

    test('a concept that names its own parts is rejected', () {
      final plan = parseArtPlan(
        '[{"concept":"a nucleus and mitochondria","pageIndex":2,"parts":['
        '{"answer":"Nucleus"},{"answer":"Mitochondria"}]}]',
        pages,
      );
      expect(plan, isEmpty);
    });

    test('malformed model output yields nothing rather than throwing', () {
      expect(parseArtPlan('no json here', pages), isEmpty);
      expect(parseArtPlan('[{"concept": 3}]', pages), isEmpty);
    });

    test('a malformed entry is skipped, not the whole plan', () {
      final plan = parseArtPlan(
        '[{"concept":"a thing","pageIndex":"two","parts":[{"answer":"Nucleus"},{"answer":"Mitochondria"}]},'
        '{"concept":"an animal cell","pageIndex":2,"parts":[{"answer":"Nucleus"},{"answer":"Mitochondria"}]}]',
        pages,
      );
      expect(plan.map((c) => c.concept), ['an animal cell']);
    });

    test('an infinite page index is skipped, not the whole plan', () {
      final plan = parseArtPlan(
        '[{"concept":"a thing","pageIndex":1e999,"parts":[{"answer":"Nucleus"},{"answer":"Mitochondria"}]},'
        '{"concept":"an animal cell","pageIndex":2,"parts":[{"answer":"Nucleus"},{"answer":"Mitochondria"}]}]',
        pages,
      );
      expect(plan.map((c) => c.concept), ['an animal cell']);
    });

    test('a synonym the page names is moved within the six the Worker reads', () {
      final plan = parseArtPlan(
        '[{"concept":"an animal cell","pageIndex":2,"parts":['
        '{"answer":"Nucleus"},'
        '{"answer":"Dictyosome","synonyms":["a1","a2","a3","a4","a5","a6","Golgi apparatus"]}]}]',
        pages,
      );
      final part = plan.single.parts.last;
      expect(part.synonyms, hasLength(kMaxArtSynonyms));
      expect(part.synonyms.first, 'Golgi apparatus');
    });

    test('grounding uses the excerpt the draw will send', () {
      final long = QuizSourcePage(
        pageIndex: 5,
        text: '${'Filler text about cells. ' * 200}The ribosome and the lysosome.',
      );
      final excerpts = artSourceExcerpts([long]);
      expect(excerpts.single.text.length, kArtSourceChars);
      final plan = parseArtPlan(
        '[{"concept":"an organelle set","pageIndex":5,"parts":[{"answer":"Ribosome"},{"answer":"Lysosome"}]}]',
        excerpts,
      );
      // Named only past the cut-off, so the Worker would refuse them.
      expect(plan, isEmpty);
    });

    test('an unknown page index is grounded on the page that names the parts', () {
      final plan = parseArtPlan(
        '[{"concept":"an animal cell","pageIndex":40,"parts":[{"answer":"Nucleus"},{"answer":"Mitochondria"}]}]',
        const [
          QuizSourcePage(pageIndex: 1, text: 'Nothing relevant here at all.'),
          ...pages,
        ],
      );
      expect(plan.single.pageIndex, 2);
    });

    test('a box at the very edge is kept, not thrown', () {
      final region = IdRegion.tryParse({'x': 0.9995, 'y': 0.2, 'w': 0.0005, 'h': 0.1});
      expect(region, isNotNull);
      expect(region!.bounds.right, lessThanOrEqualTo(1.0));
    });

    const concept = ArtConcept(
      concept: 'an animal cell',
      pageIndex: 2,
      parts: [
        (answer: 'Nucleus', synonyms: <String>[]),
        (answer: 'Mitochondria', synonyms: <String>['mitochondrion']),
      ],
    );

    Map<String, dynamic> reply({bool ok = true, List<String> issues = const []}) => {
      'ok': ok,
      'key': 'users/u/quiz-art/abc.png',
      'width': 1024,
      'height': 1024,
      'issues': issues,
      'targets': [
        {'answer': 'Nucleus', 'box': {'x': 0.1, 'y': 0.1, 'w': 0.2, 'h': 0.2}},
        {'answer': 'Mitochondria', 'box': {'x': 0.6, 'y': 0.6, 'w': 0.15, 'h': 0.1}},
      ],
    };

    test('a passing picture is unverified until the self-check', () {
      final qs = itemsFromArt(concept: concept, reply: reply(), mode: IdentificationMode.markers);
      expect(qs, hasLength(1));
      final ident = qs.single.ident!;
      expect(ident.image.isGenerated, isTrue);
      expect(ident.status, IdentificationStatus.unverified);
      expect(ident.publishable, isFalse);
      expect(ident.targets[1].synonyms, ['mitochondrion']);
      final accepted = withReview(qs, accepted: true);
      expect(accepted.single.ident!.publishable, isTrue);
      final rejected = withReview(qs, accepted: false);
      expect(rejected.single.ident!.status, IdentificationStatus.flagged);
    });

    test('a picture that failed its checks stays flagged even if accepted', () {
      final qs = itemsFromArt(
        concept: concept,
        reply: reply(ok: false, issues: ['Visible text found']),
        mode: IdentificationMode.written,
      );
      expect(qs, hasLength(2));
      expect(qs.first.ident!.status, IdentificationStatus.flagged);
      expect(withReview(qs, accepted: true).first.ident!.publishable, isFalse);
    });

    test('questions per picture follow the mode', () {
      expect(questionsPerArt(IdentificationMode.markers, 4), 1);
      expect(questionsPerArt(IdentificationMode.written, 4), 4);
      expect(questionsPerArt(IdentificationMode.hotspot, 4), 2);
      expect(artNeeded(IdentificationMode.markers, 10), kMaxArtPerQuiz);
      expect(artNeeded(IdentificationMode.written, 3), 1);
      expect(artNeeded(IdentificationMode.written, 0), 0);
    });
  });

  group('only real illustrations become identification items', () {
    PdfTextLine line(String text, double x, double y, {double w = 0.2, double h = 0.012}) =>
        PdfTextLine(text: text, x: x, y: y, w: w, h: h);

    // A chapter opener's "Summaries" panel: short wrapped bullet lines that
    // each pass as a label, next to sentence-length ones.
    final summaryPanel = [
      line('Disease is most common April through', 0.38, 0.45),
      line('September', 0.38, 0.46),
      line('Rocky Mountain spotted fever characterized', 0.38, 0.48),
      line('by high fever, severe headache, myalgias', 0.38, 0.49),
      line('Gram-negative rods', 0.06, 0.47, w: 0.1),
      line('Obligate intracellular', 0.06, 0.48, w: 0.1),
      line('Sensitive to drying, inactivated by heat', 0.06, 0.50),
    ];
    // The schistosome plate: names only.
    final plate = [
      line('Normal male schistosome', 0.1, 0.12, w: 0.18),
      line('Antibodies', 0.6, 0.14, w: 0.08),
      line('Surface', 0.7, 0.2, w: 0.06),
      line('Muscle', 0.65, 0.3, w: 0.05),
      line('Cell body', 0.6, 0.38, w: 0.07),
      line('Leukocytes', 0.72, 0.5, w: 0.08),
    ];

    test('a text panel is not a figure', () {
      expect(looksLikeTextPanel(summaryPanel), isTrue);
      expect(looksLikeTextPanel(plate), isFalse);
    });

    test('a region mostly covered by type is rejected by the pixel finder', () {
      const w = 100, h = 140;
      final rgba = Uint8List(w * h * 4)..fillRange(0, w * h * 4, 255);
      void fill(int l, int t, int r, int b, int v) {
        for (var y = t; y < b; y++) {
          for (var x = l; x < r; x++) {
            final i = (y * w + x) * 4;
            rgba[i] = v;
            rgba[i + 1] = v;
            rgba[i + 2] = (v * 0.8).round();
          }
        }
      }

      // Dark title band across the top edge, like a chapter opener.
      fill(0, 0, w, 25, 70);
      // A tinted panel striped like rows of type.
      for (var y = 60; y < 110; y += 4) {
        fill(10, y, 90, y + 2, 120);
      }
      final textBoxes = [
        for (var y = 60; y < 110; y += 4)
          QuizHighlight(x: 0.1, y: y / h, w: 0.8, h: 2 / h),
      ];
      final found = findFigureRegions(
        rgba: rgba,
        width: w,
        height: h,
        textBoxes: textBoxes,
        options: const FigureFinderOptions(textPadding: 0),
      );
      // Nothing covers most of the page, and the type panel is not a picture.
      expect(found.where((r) => r.box.w * r.box.h > 0.5), isEmpty);
      expect(
        found.where((r) => textCoverage(r.box, textBoxes) > 0.15),
        isEmpty,
      );
    });

    test('textCoverage measures the share of a box that is type', () {
      const box = QuizHighlight(x: 0, y: 0, w: 1, h: 1);
      expect(textCoverage(box, const [QuizHighlight(x: 0, y: 0, w: 0.5, h: 0.2)]), closeTo(0.1, 1e-9));
      expect(textCoverage(box, const []), 0);
    });

    // FIGURE 20-1, a micrograph with arrows and no labels.
    final micrographLines = [
      line('FIGURE 20-1 Bacillus cereus. The clear areas in the gram-positive', 0.52, 0.36, w: 0.42),
      line('rods are unstained spores (arrows).', 0.52, 0.372, w: 0.24),
    ];
    const micrograph = QuizHighlight(x: 0.52, y: 0.06, w: 0.42, h: 0.29);

    test('the caption under a figure is found and joined', () {
      expect(
        figureCaption(micrograph, micrographLines),
        'FIGURE 20-1 Bacillus cereus. The clear areas in the gram-positive '
        'rods are unstained spores (arrows).',
      );
    });

    test('what the arrows point at is read from the caption', () {
      final t = arrowTarget(figureCaption(micrograph, micrographLines)!)!;
      expect(t.answer, 'unstained spores');
      expect(t.synonyms, ['spores']);
      expect(t.subject, 'Bacillus cereus');
      expect(arrowTarget('FIGURE 3 A normal heart.'), isNull);
    });

    test('a caption with two arrow groups names the group it asks about', () {
      final t = arrowTarget(
        'FIGURE 7 Muscle. Note the nuclei (black arrows) and the fibres (white arrows).',
      )!;
      expect(t.answer, 'nuclei');
      expect(t.pointer, 'black arrows');
      // Two groups the caption cannot tell apart: not asked at all.
      expect(
        arrowTarget('FIGURE 8 Note the nuclei (arrows) and the fibres (arrows).'),
        isNull,
      );
    });

    test('an arrow question paints nothing and accepts the head noun', () {
      final q = arrowQuestion(
        5,
        micrograph,
        figureCaption(micrograph, micrographLines)!,
      )!;
      final item = q.ident!;
      expect(q.prompt, contains('Bacillus cereus'));
      expect(q.prompt, isNot(contains('spores')));
      final before = IdentificationPaintPlan.forItem(item, revealed: false);
      expect(before.markers, isEmpty);
      expect(before.covers, isEmpty);
      expect(item.publishable, isTrue);
      final draft = IdentificationDraft()..written[item.asked.single] = 'spores';
      expect(answerFromParts(gradeDraft(item, draft).parts).correct, isTrue);
      final wrong = IdentificationDraft()..written[item.asked.single] = 'rods';
      expect(answerFromParts(gradeDraft(item, wrong).parts).correct, isFalse);
    });
  });

  group('labels that wrap onto several lines', () {
    PdfTextLine l(String text, double x, double y, double w) =>
        PdfTextLine(text: text, x: x, y: y, w: w, h: 0.012);

    // FIGURE 12-2, the gram-negative cell wall.
    final wall = [
      l('Lipopolysaccharide', 0.10, 0.10, 0.12),
      l('Pore', 0.40, 0.10, 0.03),
      l('(porin', 0.40, 0.114, 0.04),
      l('proteins)', 0.40, 0.128, 0.05),
      l('Outer', 0.04, 0.30, 0.04),
      l('membrane', 0.02, 0.314, 0.06),
      l('Periplasmic', 0.01, 0.36, 0.07),
      l('space', 0.05, 0.374, 0.03),
      l('Nutrient-binding', 0.12, 0.60, 0.11),
      l('protein', 0.12, 0.614, 0.05),
      l('Carrier protein', 0.28, 0.62, 0.10),
      l('Lipoprotein', 0.50, 0.58, 0.08),
      l('Peptidoglycan', 0.42, 0.63, 0.09),
    ];

    test('a label set over three lines is one label', () {
      final texts = mergeStackedLabelLines(wall).map((x) => x.text).toList();
      expect(texts, contains('Pore (porin proteins)'));
      expect(texts, contains('Outer membrane'));
      expect(texts, contains('Periplasmic space'));
      expect(texts, contains('Nutrient-binding protein'));
      expect(texts, isNot(contains('(porin')));
      expect(texts, isNot(contains('proteins)')));
    });

    test('runs on one baseline join left to right whichever sits higher', () {
      final runs = [
        PdfTextLine(text: 'protein', x: 0.40, y: 0.6200, w: 0.05, h: 0.012),
        PdfTextLine(text: 'Carrier', x: 0.343, y: 0.6205, w: 0.052, h: 0.012),
      ];
      final texts = mergeStackedLabelLines(runs).map((x) => x.text).toList();
      expect(texts, contains('Carrier protein'));
    });

    test('separate labels nearby stay separate', () {
      final texts = mergeStackedLabelLines(wall).map((x) => x.text).toList();
      expect(texts, contains('Lipopolysaccharide'));
      expect(texts, contains('Carrier protein'));
      expect(texts, contains('Lipoprotein'));
      expect(texts, contains('Peptidoglycan'));
      expect(texts.where((t) => t.startsWith('Outer')), hasLength(1));
      expect(texts.any((t) => t.contains('Outer') && t.contains('Periplasmic')), isFalse);
    });

    test('the merged label is one question, covered as one block', () {
      final labels = harvestFigureLabels(wall, assumeFigure: true);
      final pore = labels.singleWhere((x) => x.text.startsWith('Pore'));
      expect(pore.box.y, closeTo(0.10, 1e-9));
      expect(pore.box.y + pore.box.h, closeTo(0.14, 1e-9));
      expect(labels.where((x) => x.text.contains('porin')), hasLength(1));
    });

    test('either half of a bracketed label is accepted', () {
      final t = target('p', 'Pore (porin proteins)', const IdRect(x: 0, y: 0, w: 0.1, h: 0.1));
      expect(gradeWrittenTarget('pore', t), GradeVerdict.correct);
      expect(gradeWrittenTarget('porin proteins', t), GradeVerdict.correct);
      expect(gradeWrittenTarget('lipoprotein', t), GradeVerdict.incorrect);
    });

    test('a hyphen split across lines is rejoined', () {
      final merged = mergeStackedLabelLines([
        l('Peptido-', 0.4, 0.2, 0.06),
        l('glycan', 0.4, 0.214, 0.05),
      ]);
      expect(merged.single.text, 'Peptidoglycan');
    });
  });

  group('no half-names, whatever the figure', () {
    PdfTextLine l(String text, double x, double y, double w) =>
        PdfTextLine(text: text, x: x, y: y, w: w, h: 0.012);

    test('a piece that is visibly part of a longer name is never a label', () {
      for (final piece in [
        '(porin', 'proteins)', 'Peptido-', 'Lining of', 'and vein',
        'of the', 'Smooth /', ') muscle', 'Inner "core',
      ]) {
        expect(isLabelFragment(piece), isTrue, reason: piece);
      }
      for (final whole in [
        'Pore (porin proteins)', 'Outer membrane', 'Nutrient-binding protein',
        'Step 3 Decolorizer', 'Loop of Henle', 'Rough ER',
      ]) {
        expect(isLabelFragment(whole), isFalse, reason: whole);
      }
    });

    test('fragments the joiner cannot pair are dropped, not asked', () {
      // Misaligned pieces of one label (a leader line runs between them).
      final labels = harvestFigureLabels([
        l('Basement', 0.10, 0.20, 0.07),
        l('membrane (of', 0.30, 0.40, 0.09),
        l('epithelium)', 0.60, 0.70, 0.08),
        l('Capillary', 0.50, 0.10, 0.07),
      ], assumeFigure: true);
      final texts = labels.map((x) => x.text).toList();
      expect(texts, containsAll(['Basement', 'Capillary']));
      expect(texts.where((t) => t.contains('(') || t.contains(')')), isEmpty);
    });

    test('two runs on one baseline are one label', () {
      final merged = mergeStackedLabelLines([
        l('Carrier', 0.28, 0.62, 0.05),
        l('protein', 0.335, 0.62, 0.05),
        l('Peptidoglycan', 0.60, 0.62, 0.09),
      ]);
      final texts = merged.map((x) => x.text).toList();
      expect(texts, contains('Carrier protein'));
      expect(texts, contains('Peptidoglycan'));
      expect(texts, hasLength(2));
    });
  });

  group('what the student sees of a PDF figure', () {
    // Panel B of FIGURE 12-2, with one label set just above the artwork.
    const panel = QuizHighlight(x: 0.25, y: 0.40, w: 0.45, h: 0.35);
    final labels = [
      const FigureLabel(text: 'Structural and enzymatic proteins', box: QuizHighlight(x: 0.30, y: 0.37, w: 0.25, h: 0.015)),
      const FigureLabel(text: 'Nutrient-binding protein', box: QuizHighlight(x: 0.28, y: 0.70, w: 0.11, h: 0.03)),
      const FigureLabel(text: 'Carrier protein', box: QuizHighlight(x: 0.42, y: 0.715, w: 0.10, h: 0.015)),
      const FigureLabel(text: 'Lipoprotein', box: QuizHighlight(x: 0.58, y: 0.69, w: 0.08, h: 0.015)),
    ];

    test('every blank is fully inside the crop', () {
      final qs = identificationItemsFromLabels(
        9, labels, mode: IdentificationMode.written, region: panel);
      final crop = qs.first.ident!.image.crop;
      expect(crop[1], lessThan(0.37));
      for (final t in qs.first.ident!.targets) {
        final b = t.region.bounds;
        expect(b.top, greaterThan(0), reason: t.answer);
        expect(b.bottom, lessThan(1), reason: t.answer);
      }
    });

    test('the page preview highlights only the asked label', () {
      final qs = identificationItemsFromLabels(
        9, labels, mode: IdentificationMode.written, region: panel);
      final q = qs.firstWhere((q) => q.acceptedAnswer == 'Nutrient-binding protein');
      expect(q.location, isNotNull);
      expect(q.location!.exact, isTrue);
      expect(q.location!.marks, hasLength(1));
      expect(q.location!.marks.single.x, 0.28);
      expect(q.location!.pageIndex, 9);
    });

    test('a markers question highlights each of its labels once', () {
      final q = identificationItemsFromLabels(
        9, labels, mode: IdentificationMode.markers, region: panel).single;
      expect(q.location!.marks, hasLength(4));
    });
  });

  group('callouts: a name, then notes about it', () {
    PdfTextLine l(String text, double x, double y, double w) =>
        PdfTextLine(text: text, x: x, y: y, w: w, h: 0.012);

    // The antifungal-targets figure: each callout is a structure name, then
    // "Inhibitors of:" and drug names, sometimes indented.
    final page = [
      l('Cell wall', 0.57, 0.100, 0.06),
      l('Inhibitors of:', 0.57, 0.114, 0.07),
      l('Glucan synthesis', 0.57, 0.128, 0.09),
      l('Echinocandins', 0.585, 0.142, 0.08),
      l('Inhibition of:', 0.33, 0.110, 0.07),
      l('Protein synthesis', 0.33, 0.124, 0.09),
      l('Sordarins', 0.345, 0.138, 0.06),
      l('Cell', 0.70, 0.300, 0.03),
      l('membrane', 0.70, 0.314, 0.06),
      l('Inhibitors of:', 0.70, 0.328, 0.07),
      l('Ergosterol synthesis', 0.70, 0.342, 0.11),
      l('Azoles', 0.715, 0.356, 0.04),
      l('Allylamines', 0.715, 0.370, 0.06),
      l('Direct membrane', 0.66, 0.600, 0.10),
      l('damage', 0.66, 0.614, 0.05),
      l('Polyenes', 0.675, 0.628, 0.06),
      l('Disruption of:', 0.30, 0.580, 0.08),
      l('Microtubules and', 0.30, 0.594, 0.09),
      l('inhibition of mitosis', 0.30, 0.608, 0.11),
      l('Griseofulvin', 0.315, 0.622, 0.07),
      l('Mitochondria', 0.40, 0.400, 0.07),
      l('Nucleus', 0.47, 0.360, 0.05),
      l('Ribosomes', 0.42, 0.280, 0.06),
    ];

    test('only the structure names are asked', () {
      final texts = harvestFigureLabels(page, assumeFigure: true)
          .map((x) => x.text)
          .toSet();
      expect(
        texts,
        {
          'Cell wall', 'Cell membrane', 'Direct membrane damage',
          'Mitochondria', 'Nucleus', 'Ribosomes',
        },
      );
    });

    test('a colon line never joins the name above it', () {
      final merged = mergeStackedLabelLines(page).map((x) => x.text).toList();
      expect(merged, contains('Cell membrane'));
      expect(merged, contains('Inhibitors of:'));
      expect(merged.any((t) => t.contains('membrane Inhibitors')), isFalse);
    });

    test('notes are recognised by the colon and by indentation', () {
      final merged = mergeStackedLabelLines(page);
      final notes = calloutNotes(merged).map((x) => x.text).toSet();
      for (final drug in ['Azoles', 'Sordarins', 'Polyenes', 'Griseofulvin', 'Ergosterol']) {
        expect(notes.any((n) => n.contains(drug)), isTrue, reason: drug);
      }
      expect(notes, isNot(contains('Cell membrane')));
      expect(notes, isNot(contains('Mitochondria')));
    });

    test('ordinary stacked labels are not mistaken for notes', () {
      final labels = harvestFigureLabels([
        l('Outer membrane', 0.04, 0.30, 0.09),
        l('Periplasmic space', 0.04, 0.36, 0.10),
        l('Cytoplasmic membrane', 0.04, 0.42, 0.12),
      ], assumeFigure: true);
      expect(labels, hasLength(3));
    });
  });
}
