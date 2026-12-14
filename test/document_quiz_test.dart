import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/ai/formula_style.dart';
import 'package:notably/core/ai/gemini_service.dart';
import 'package:notably/features/editor/quiz/quiz_align.dart';
import 'package:notably/features/editor/quiz/quiz_generator.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';
import 'package:notably/features/editor/quiz/solution_labels.dart';
import 'package:notably/features/flashcards/flashcard_generator.dart';

/// Quizzes built from the questions a document already contains, and the
/// problem-solving kind. Fixtures are shaped like the two real handouts this
/// was built against: a reviewer that prints "Correct Answer: B. Globe valve"
/// with no option list, and a problem set with options but no key.
void main() {
  group('documentQuestionFromJson', () {
    test('uses the document key and strips option letters', () {
      final q = documentQuestionFromJson({
        'kind': 'multipleChoice',
        'prompt': '31. Which type of valve is best for throttling steam flow?',
        'choices': [
          'A. Gate valve',
          'B. Globe valve',
          'C. Check valve',
          'D. Ball valve',
        ],
        'correctIndex': 0, // wrong on purpose: the text wins
        'acceptedAnswer': 'B. Globe valve',
        'answerSource': 'document',
        'explanation': 'A globe valve throttles flow. See page 1.',
        'pageIndex': 0,
      })!;
      expect(
        q.prompt,
        'Which type of valve is best for throttling steam flow?',
      );
      expect(q.choices, [
        'Gate valve',
        'Globe valve',
        'Check valve',
        'Ball valve',
      ]);
      expect(q.correctIndex, 1);
      expect(q.acceptedAnswer, 'Globe valve');
      expect(q.answerOrigin, QuizAnswerOrigin.document);
    });

    test('a bare letter answer maps to its option', () {
      final q = documentQuestionFromJson({
        'kind': 'problemSolving',
        'prompt':
            'A chain and sprocket has 18 teeth with chain pitch of 1/2 in. '
            'Find the pitch diameter of sprocket.',
        'choices': ['0.879 in', '1.879 in', '2.879 in', '3.879 in'],
        'acceptedAnswer': 'C',
        'answerSource': 'ai',
        'explanation': 'Given: P = 0.5 in\nResult: D = 2.879 in\nSee page 1.',
      })!;
      expect(q.kind, QuizKind.problemSolving);
      expect(q.correctIndex, 2);
      expect(q.acceptedAnswer, '2.879 in');
      expect(q.answerOrigin, QuizAnswerOrigin.ai);
    });

    test('an answer that is not claimed as the document\'s counts as AI', () {
      final q = documentQuestionFromJson({
        'kind': 'shortAnswer',
        'prompt': 'What does RC 40 mean?',
        'acceptedAnswer': '1/2 in pitch',
      })!;
      expect(q.answerOrigin, QuizAnswerOrigin.ai);
      expect(q.choices, isEmpty);
    });

    test('true/false is normalised from the accepted answer', () {
      final q = documentQuestionFromJson({
        'kind': 'trueFalse',
        'prompt': 'Hoop stress is twice the longitudinal stress.',
        'choices': ['T', 'F'],
        'acceptedAnswer': 'true',
        'answerSource': 'document',
      })!;
      expect(q.choices, ['True', 'False']);
      expect(q.correctIndex, 0);
      expect(q.acceptedAnswer, 'True');
    });

    test('multiple choice without readable options becomes short answer', () {
      final q = documentQuestionFromJson({
        'kind': 'multipleChoice',
        'prompt': 'Which device prevents reverse flow in piping?',
        'choices': [],
        'acceptedAnswer': 'Check valve',
      })!;
      expect(q.kind, QuizKind.shortAnswer);
      expect(q.acceptedAnswer, 'Check valve');
    });

    test('unanswerable items are dropped', () {
      expect(
        documentQuestionFromJson({'prompt': '', 'acceptedAnswer': 'x'}),
        isNull,
      );
      expect(
        documentQuestionFromJson({
          'kind': 'shortAnswer',
          'prompt': 'Name the valve.',
          'acceptedAnswer': '',
        }),
        isNull,
      );
      expect(
        documentQuestionFromJson({
          'kind': 'multipleChoice',
          'prompt': 'Pick one.',
          'choices': ['a', 'b'],
          'correctIndex': 7,
          'acceptedAnswer': 'zzz',
        }),
        isNull,
      );
    });

    test('identification is not kept for lifted questions', () {
      final q = documentQuestionFromJson({
        'kind': 'identification',
        'prompt': 'Identify the valve that opens under forward pressure.',
        'acceptedAnswer': 'Check valve',
      })!;
      expect(q.kind, QuizKind.shortAnswer);
    });
  });

  group('review fixes', () {
    test('a keyed option keeps its sign', () {
      final q = documentQuestionFromJson({
        'kind': 'multipleChoice',
        'prompt': 'What is the freezing point here?',
        'choices': ['-5 °C', '5 °C', '0 °C'],
        'correctIndex': 1,
        'acceptedAnswer': '5 °C',
      })!;
      expect(q.correctIndex, 1);
    });

    test('one malformed row does not cost the others', () {
      final qs = parseDocumentQuizQuestions(jsonEncode([
        {'kind': 'shortAnswer', 'prompt': 'Name the valve.', 'acceptedAnswer': 'Globe valve'},
        {'kind': 'multipleChoice', 'prompt': 'Pick one.', 'choices': 'A, B', 'correctIndex': 'x'},
      ]));
      expect(qs.map((q) => q.prompt), contains('Name the valve.'));
    });

    test('a brace inside an unfinished string is not an element boundary', () {
      const reply = '[{"prompt":"First?","acceptedAnswer":"one"},'
          '{"prompt":"Second uses } in text and is cut';
      final items = decodeQuizQuestionArray(reply);
      expect(items, hasLength(1));
      expect((items.single as Map)['prompt'], 'First?');
    });

    test('numeric answers compare by value and unit', () {
      expect(answersMatch('0.50 in', '0.5 in'), isTrue);
      expect(answersMatch('5 in', '0.5 in'), isFalse);
      expect(answersMatch('0.5', '0.5 in'), isTrue);
      expect(answersMatch('5 mW', '5 MW'), isFalse);
      expect(answersMatch('-5 °C', '5 °C'), isFalse);
      expect(answersMatch('mitochondria', 'Mitochondria'), isTrue);
    });

    test('inline-answer pages stay within the budget', () {
      final passages = [
        for (var i = 0; i < 8; i++)
          SourcePassage(pageIndex: i, sentence: 'Q$i. Which valve?\nCorrect Answer: B. ${'x' * 5990}'),
        const SourcePassage(pageIndex: 8, sentence: 'Answer Key\n1. B 2. C'),
      ];
      final pages = documentQuizPages(passages, maxChars: 20000);
      final total = pages.fold<int>(0, (n, p) => n + p.text.length);
      expect(total, lessThanOrEqualTo(20000));
      expect(pages.map((p) => p.pageIndex), contains(8));
      // The budget kept the questions too, not just the key.
      expect(pages.map((p) => p.pageIndex), contains(0));
    });

    test('a dropped empty option does not move the key onto its neighbour', () {
      final q = documentQuestionFromJson({
        'kind': 'multipleChoice',
        'prompt': 'Which valve throttles flow?',
        'choices': ['Gate valve', null, 'Globe valve', 'Ball valve'],
        'acceptedAnswer': 'C',
      });
      expect(q!.choices[q.correctIndex], 'Globe valve');

      final byIndex = documentQuestionFromJson({
        'kind': 'multipleChoice',
        'prompt': 'Which valve throttles flow?',
        'choices': ['Gate valve', '', 'Globe valve', 'Ball valve'],
        'correctIndex': 2,
      });
      expect(byIndex!.choices[byIndex.correctIndex], 'Globe valve');

      // The keyed slot itself was empty: no answer, rather than the next one.
      expect(
        documentQuestionFromJson({
          'kind': 'multipleChoice',
          'prompt': 'Which valve throttles flow?',
          'choices': ['Gate valve', null, 'Globe valve', 'Ball valve'],
          'acceptedAnswer': 'B',
        }),
        isNull,
      );
    });

    test('fractions are read as values before the unit', () {
      expect(answersMatch('1/2 in', '0.5 in'), isTrue);
      expect(answersMatch('1', '1/2 in'), isFalse);
      expect(answersMatch('0.5', '1/2 in'), isTrue);
      expect(answersMatch('1 1/2 in', '1.5 in'), isTrue);
      expect(answersMatch('5 1/s', '5 1/s'), isTrue);
      expect(parseNumericAnswer('1/2 in'), (value: 0.5, unit: 'in'));
    });
  });

  group('parseDocumentQuizQuestions / truncation', () {
    final item = {
      'kind': 'shortAnswer',
      'prompt': 'What is hoop stress?',
      'acceptedAnswer': 'Circumferential stress',
      'answerSource': 'document',
    };

    test('a complete array is not truncated', () {
      final text = jsonEncode([item, item]);
      expect(quizResponseTruncated(text), isFalse);
      expect(parseDocumentQuizQuestions(text), hasLength(2));
    });

    test('a cut-off array is truncated and keeps the complete items', () {
      final full = jsonEncode([item, item]);
      final cut = full.substring(0, full.length - 20);
      expect(quizResponseTruncated(cut), isTrue);
      expect(parseDocumentQuizQuestions(cut), hasLength(1));
    });

    test('an empty array (no questions in the file) is not truncated', () {
      expect(quizResponseTruncated('[]'), isFalse);
      expect(parseDocumentQuizQuestions('[]'), isEmpty);
    });
  });

  group('documentQuizPages', () {
    test('keeps question text the prose filter would drop', () {
      final pages = documentQuizPages([
        SourcePassage(
          pageIndex: 0,
          sentence: '1. Find the pitch diameter.\nA. 0.879 in  B. 1.879 in',
        ),
      ]);
      expect(pages.single.text, contains('A. 0.879 in'));
    });

    test('keeps the answer key even past the budget', () {
      final filler = 'x' * 900;
      final pages = documentQuizPages([
        for (var i = 0; i < 5; i++)
          SourcePassage(pageIndex: i, sentence: '$i $filler'),
        const SourcePassage(pageIndex: 5, sentence: 'ANSWER KEY\n1. C  2. B'),
      ], maxChars: 2000);
      expect(pages.map((p) => p.pageIndex), contains(5));
      expect(
        pages.fold<int>(0, (n, p) => n + p.text.length),
        lessThanOrEqualTo(2000),
      );
    });

    test('recognises inline "Correct Answer:" pages as answer pages', () {
      expect(
        looksLikeAnswerKey('31. Which valve?\nCorrect Answer: B. Globe valve'),
        isTrue,
      );
      expect(
        looksLikeAnswerKey('Valves regulate flow in a piping system.'),
        isFalse,
      );
    });
  });

  group('models', () {
    test('QuizConfig keeps its origin through the offline queue', () {
      const config = QuizConfig(
        count: 20,
        kinds: {},
        difficulty: QuizDifficulty.medium,
        timer: QuizTimerMode.off,
        origin: QuizOrigin.document,
      );
      final back = QuizConfig.fromJson(config.toJson());
      expect(back.origin, QuizOrigin.document);
      // No kinds needed: a worksheet's questions keep their own format.
      expect(back.canStart, isTrue);
      expect(QuizConfig.defaults.canStart, isFalse);
      expect(QuizConfig.fromJson(const {}).origin, QuizOrigin.generate);
    });

    test('answer origin survives history and lifted options never move', () {
      const q = QuizQuestion(
        kind: QuizKind.multipleChoice,
        prompt: 'Which valve is quick-operating and quarter-turn?',
        choices: [
          'Globe valve',
          'Ball valve',
          'Needle valve',
          'All of the above',
        ],
        correctIndex: 1,
        acceptedAnswer: 'Ball valve',
        explanation: '',
        pageIndex: 0,
        answerOrigin: QuizAnswerOrigin.document,
      );
      final back = QuizQuestion.fromJson(q.toJson());
      expect(back.answerOrigin, QuizAnswerOrigin.document);
      for (var seed = 0; seed < 10; seed++) {
        expect(back.withShuffledChoices(Random(seed)).choices, q.choices);
      }
      expect(
        back.copyWith(pageIndex: 3).answerOrigin,
        QuizAnswerOrigin.document,
      );
    });

    test(
      'problem solving round-trips and targets the question on the page',
      () {
        const q = QuizQuestion(
          kind: QuizKind.problemSolving,
          prompt:
              'A 20-tooth sprocket turns at 400 rpm with 0.75 in pitch. '
              'What is the chain speed?',
          choices: ['500 fpm', '6000 fpm', '250 fpm', '41.7 fpm'],
          correctIndex: 0,
          acceptedAnswer: '500 fpm',
          explanation: '',
          pageIndex: 2,
        );
        final back = QuizQuestion.fromJson(q.toJson());
        expect(back.kind, QuizKind.problemSolving);
        expect(back.kind.label, 'Problem solving');
        expect(back.kind.isWritten, isFalse);
        expect(back.sourceTarget.answer, q.prompt);
      },
    );
  });

  group('prompts', () {
    test(
      'document prompt covers keys, rebuilt options, garbling and solving',
      () {
        final prompt = buildDocumentQuizPrompt(
          context: 'CTX',
          maxQuestions: 25,
        );
        expect(prompt, contains('up to 25 questions'));
        expect(prompt, contains('"answerSource": "document"'));
        expect(prompt, contains('Explanation of Incorrect Choices'));
        expect(prompt, contains('GARBLED TEXT'));
        expect(prompt, contains('Formula:'));
        expect(prompt, contains('never LaTeX'));
        expect(prompt, endsWith('CTX\n\n'));
      },
    );

    test('flashcard prompt adds formula and problem cards only when asked', () {
      final pages = [
        (page: 1, text: 'D = P / sin(180/N) gives pitch diameter.'),
      ];
      final plain = buildFlashcardPrompt(pages, count: 10);
      final problems = buildFlashcardPrompt(
        pages,
        count: 10,
        problemSolving: true,
      );
      expect(plain, isNot(contains('FORMULAS AND PROBLEM SOLVING')));
      expect(problems, contains('FORMULAS AND PROBLEM SOLVING'));
      expect(problems, contains('Formula card'));
      // Both forbid TeX: the study screen renders plain text.
      expect(plain, contains('never LaTeX'));
    });
  });

  group('worked solutions', () {
    test('labels are split out only at the start of a line', () {
      final segs = splitSolutionLabels(
        'Given: P = 0.5 in\nStep 1: 180°/18 = 10°\nAnswer: D = 2.879 in, '
        'so the result: stays plain',
      );
      expect(
        [
          for (final s in segs)
            if (s.isLabel) s.text,
        ],
        ['Given:', 'Step 1:', 'Answer:'],
      );
      expect(
        segs.map((s) => s.text).join(),
        contains('the result: stays plain'),
      );
    });

    test('plain explanations pass through untouched', () {
      const text = 'Globe valves throttle flow. See page 1.';
      expect(splitSolutionLabels(text), [(text: text, isLabel: false)]);
    });

    test('the shared format names every label the screen bolds', () {
      for (final label in [
        'Concept:',
        'Given:',
        'Find:',
        'Formula:',
        'Step 1:',
        'Answer:',
        'Check:',
        'Common mistake:',
      ]) {
        expect(kWorkedSolutionFormat, contains(label));
        expect(
          splitSolutionLabels('$label x').first.isLabel,
          isTrue,
          reason: label,
        );
      }
      // Document quizzes get the same format.
      expect(
        buildDocumentQuizPrompt(context: '', maxQuestions: 5),
        contains('Common mistake:'),
      );
    });
  });

  group('generateExamQuiz order', () {
    setUpAll(() => loadQuizStopWords(contents: 'the\nand'));

    QuizQuestion problem(int i) => QuizQuestion(
      kind: QuizKind.problemSolving,
      prompt:
          'A sprocket with ${20 + i} teeth turns at 600 rpm. '
          'What is the chain speed?',
      choices: ['${i}00 fpm', '${i}10 fpm', '${i}20 fpm', '${i}30 fpm'],
      correctIndex: 0,
      acceptedAnswer: '${i}00 fpm',
      explanation:
          'Concept: chain speed is pitch times teeth times speed.\n'
          'Answer: ${i}00 fpm\nSee page 1.',
      pageIndex: 0,
    );

    test('deals the questions out of source order', () async {
      final source = [for (var i = 1; i <= 8; i++) problem(i)];
      final quiz = await generateExamQuiz(
        passages: const [
          SourcePassage(
            pageIndex: 0,
            sentence: 'V = P·N·n / 12 gives the chain speed in fpm.',
          ),
        ],
        config: const QuizConfig(
          count: 8,
          kinds: {QuizKind.problemSolving},
          difficulty: QuizDifficulty.medium,
          timer: QuizTimerMode.off,
        ),
        ai: _FakeAi(source),
        random: Random(3),
      );
      final prompts = quiz.map((q) => q.prompt).toList();
      expect(prompts.toSet(), source.map((q) => q.prompt).toSet());
      expect(prompts, isNot(source.map((q) => q.prompt).toList()));
    });
  });
}

/// Returns a fixed batch, so the generator's own handling is what is tested.
class _FakeAi extends AiQuizGenerator {
  _FakeAi(this.reply) : super(GeminiService(apiKey: 'test'));
  final List<QuizQuestion> reply;

  @override
  Future<List<QuizQuestion>> generate({
    List<QuizSourcePage> textPages = const [],
    List<QuizSourceImage> images = const [],
    required QuizConfig config,
    String? additionalInstructions,
  }) async => reply;
}
