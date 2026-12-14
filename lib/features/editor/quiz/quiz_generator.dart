import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../core/ai/gemini_service.dart';
import 'quiz_align.dart';
import 'quiz_distribution.dart';
import '../../../core/sync/user_telemetry.dart';
import 'quiz_models.dart';
import 'quiz_quality.dart';

/// True when extracted text is too thin and Gemini should read page images
/// instead (scans, photos, slides, image-only PDFs).
bool shouldUsePageImages({
  required List<QuizSourcePage> compactText,
  required bool hasPageImages,
}) {
  if (!hasPageImages) return false;
  final chars = compactText.fold<int>(0, (n, p) => n + p.text.length);
  return compactText.length < 2 || chars < 500;
}

/// Extra items requested on the first pass so the exam-style filter can drop
/// a few without shrinking a 25-question quiz to 5–8.
int quizOversampleCount(int wanted) {
  if (wanted <= 0) return 0;
  return max(wanted, (wanted * 1.4).ceil());
}

/// Builds an exam-style quiz with Gemini. Offline requests are queued in the UI.
///
/// Gemini often returns fewer than asked (thinking tokens, truncated JSON),
/// and [keepExamStyle] drops stems that fail the exam-style rules. We oversample
/// and top up so the student actually gets [QuizConfig.count].
Future<List<QuizQuestion>> generateExamQuiz({
  required List<SourcePassage> passages,
  required QuizConfig config,
  required AiQuizGenerator ai,
  String? additionalInstructions,
  List<QuizSourceImage> images = const [],
  /// Exact questions per kind. When given, each round asks for what is still
  /// missing kind by kind, and a kind the model under-delivers is backfilled
  /// from the others' extras so the total holds. See quiz_distribution.dart.
  Map<QuizKind, int>? quotas,
  /// Deals the final order; injectable so tests get a stable one.
  Random? random,
}) async {
  // Calculation problems live in formulas and worked examples, which the
  // prose filter in [compactQuizPages] throws away: "D = P / sin(180°/N)" has
  // no verb and is under forty characters. Those pages go in whole.
  final pages = config.kinds.contains(QuizKind.problemSolving)
      ? documentQuizPages(passages, maxChars: 18000, maxPageChars: 4000)
      : compactQuizPages(passages);
  if (pages.isEmpty && images.isEmpty) {
    throw StateError('No readable text or page images to quiz from.');
  }
  await loadQuizStopWords();

  final wanted = config.count;
  final kept = <QuizQuestion>[];
  final seen = <String>{};
  final split = quotas == null
      ? null
      : {
          for (final e in quotas.entries)
            if (e.value > 0) e.key: e.value,
        };
  final byKind = <QuizKind, List<QuizQuestion>>{};
  int filled() => split == null
      ? kept.length
      : split.entries.fold<int>(
          0,
          (n, e) => n + min(e.value, byKind[e.key]?.length ?? 0),
        );

  for (var round = 0; round < 3 && filled() < wanted; round++) {
    final need = wanted - filled();
    // What each kind still lacks. Asking for "N questions of these kinds"
    // left the split to the model; naming the count per kind does not.
    final missing = split == null
        ? null
        : {
            for (final e in split.entries)
              if (e.value > (byKind[e.key]?.length ?? 0))
                e.key: e.value - (byKind[e.key]?.length ?? 0),
          };
    // The request per kind comes first and the total is their sum, so the
    // prompt never demands one number overall and another by kind.
    final perKind = missing == null || missing.isEmpty
        ? null
        : {
            for (final e in missing.entries)
              e.key: round == 0 ? quizOversampleCount(e.value) : e.value + 1,
          };
    final ask = perKind != null
        ? perKind.values.fold<int>(0, (n, v) => n + v)
        : round == 0
        ? quizOversampleCount(wanted)
        : min(wanted, need + 4);
    final splitLine = perKind == null
        ? null
        : 'Split the questions by kind, exactly: '
              '${perKind.entries.map((e) => '${e.value} ${e.key.name}').join(', ')}.';
    var extra = [
      if (additionalInstructions != null &&
          additionalInstructions.trim().isNotEmpty)
        additionalInstructions.trim(),
      ?splitLine,
    ].join('\n\n');
    if (seen.isNotEmpty) {
      final avoid = seen.take(24).map((p) => '- $p').join('\n');
      extra = [
        if (extra.isNotEmpty) extra,
        'Do not repeat these questions:\n$avoid',
        'Write $ask NEW questions. Return exactly $ask items.',
      ].join('\n\n');
    }
    final List<QuizQuestion> raw;
    try {
      raw = await ai.generate(
        textPages: pages,
        images: images,
        config: config.copyWith(
          count: ask,
          kinds: missing == null || missing.isEmpty
              ? null
              : missing.keys.toSet(),
        ),
        additionalInstructions: extra.isEmpty ? null : extra,
      );
    } on FormatException catch (e) {
      // One unreadable reply (cut off, prose instead of JSON) costs a round,
      // not the quiz: the next round asks again, and only when every round
      // fails does the student see an error.
      debugPrint('Quiz round ${round + 1}: unreadable reply ($e)');
      continue;
    }
    final batch = keepRequestedKinds(
      keepExamStyle(alignQuestionsToSource(raw, pages)),
      config.kinds,
    );
    debugPrint(
      'Quiz round ${round + 1}: asked $ask, parsed ${raw.length}, '
      'usable ${batch.length}',
    );
    for (final q in batch) {
      // The options are part of the key: "Which of the following is
      // correct?" can head two different questions.
      final key = _dedupKey(q, unorderedChoices: true);
      if (key.isEmpty || !seen.add(key)) continue;
      kept.add(q);
      byKind.putIfAbsent(q.kind, () => []).add(q);
      if (split == null && kept.length >= wanted) break;
    }
  }

  if (kept.isEmpty) {
    throw StateError('Gemini did not return usable exam questions. Try again.');
  }
  final quiz = split != null
      ? fillQuotas(total: wanted, quotas: split, pools: byKind)
      : kept.take(wanted).toList();
  // The model writes in source order — problem 1 of the handout first, then
  // problem 2 — and the quotas group by kind. A practice exam that follows
  // the book page by page is easier than it should be, so the order is
  // dealt fresh. Document quizzes do not come through here; they keep the
  // author's order.
  return quiz..shuffle(random ?? Random());
}

List<QuizQuestion> keepExamStyle(List<QuizQuestion> questions) => [
  for (final q in questions)
    if (isExamStyleQuestion(q)) q,
];

List<QuizQuestion> keepRequestedKinds(
  List<QuizQuestion> questions,
  Set<QuizKind> kinds,
) {
  if (kinds.isEmpty) return questions;
  return [
    for (final q in questions)
      if (kinds.contains(q.kind)) q,
  ];
}

/// Builds a quiz from the questions the document already contains.
///
/// Worksheets, past papers and problem sets are the student's real exam
/// material; rewriting them would throw away exactly what they want to
/// practise. Each question keeps its wording, its options and their order.
/// Where the document has an answer key, that key is used as-is; where it
/// does not, the model solves the item and says so (see [QuizAnswerOrigin]).
///
/// [QuizConfig.count] is a ceiling here, not a target: a 15-item worksheet
/// makes a 15-question quiz, and nothing is invented to fill the gap.
Future<List<QuizQuestion>> extractDocumentQuiz({
  required List<SourcePassage> passages,
  required QuizConfig config,
  required AiQuizGenerator ai,
  List<QuizSourceImage> images = const [],
}) async {
  final pages = documentQuizPages(passages);
  if (pages.isEmpty && images.isEmpty) {
    throw StateError('No readable text or page images to find questions in.');
  }
  await loadQuizStopWords();

  final wanted = config.count;
  final kept = <QuizQuestion>[];
  final seen = <String>{};
  String? extra;
  // A long problem set can run past the output limit. Only then is another
  // round worth paying for — asking "any more?" of a finished worksheet costs
  // a call that returns [].
  for (var round = 0; round < 3 && kept.length < wanted; round++) {
    final batch = await ai.extractFromDocument(
      textPages: pages,
      images: images,
      maxQuestions: wanted - kept.length,
      additionalInstructions: extra,
    );
    var added = 0;
    for (final q in batch.questions) {
      // Review handouts repeat items word for word (the pipe refresher asks
      // about check valves twice); one copy is enough.
      // The options are part of the key: "Which of the following is
      // correct?" can head two different questions.
      final key = _dedupKey(q);
      if (!seen.add(key)) continue;
      kept.add(q);
      added++;
      if (kept.length >= wanted) break;
    }
    debugPrint(
      'Document quiz round ${round + 1}: parsed ${batch.questions.length}, '
      'kept $added, truncated ${batch.truncated}',
    );
    if (!batch.truncated || added == 0) break;
    extra =
        'You have already extracted every question up to and including '
        'this one:\n"${kept.last.prompt}"\n'
        'Continue with the questions that come AFTER it in the document. '
        'Do not repeat any earlier question.';
  }
  return kept.take(wanted).toList();
}

/// Pages for [extractDocumentQuiz], whole rather than filtered.
///
/// [compactQuizPages] keeps only sentences that read like teachable prose,
/// which is exactly what a question is not: numbered stems, option rows and
/// "1. B  2. D" answer keys would all be thrown away. Separate answer-key
/// pages get a reserved share of the budget, taken from the end of the
/// selection first, since a key usually sits at the very end of the file and
/// is the part that matters most. The reserve is bounded: a worksheet with an
/// inline "Correct Answer:" on every page is all questions, and letting each
/// of those pages bypass the budget crowded out the rest (and could pass the
/// gateway's prompt limit). Inline-answer pages count as question pages.
List<QuizSourcePage> documentQuizPages(
  List<SourcePassage> passages, {
  int maxChars = 40000,
  int maxPageChars = 6000,
}) {
  final all = <QuizSourcePage>[];
  for (final p in passages) {
    var text = p.sentence.trim();
    if (text.isEmpty) continue;
    if (text.length > maxPageChars) text = text.substring(0, maxPageChars);
    all.add(QuizSourcePage(pageIndex: p.pageIndex, text: text));
  }
  final reserve = maxChars ~/ 3;
  final keys = <int>{};
  var reserved = 0;
  for (final page in all.reversed) {
    if (!looksLikeSeparateAnswerKey(page.text)) continue;
    if (reserved + page.text.length > reserve) continue;
    keys.add(page.pageIndex);
    reserved += page.text.length;
  }
  var budget = maxChars - reserved;
  final out = <QuizSourcePage>[];
  for (final page in all) {
    if (keys.contains(page.pageIndex)) {
      out.add(page);
      continue;
    }
    if (page.text.length > budget) continue;
    out.add(page);
    budget -= page.text.length;
  }
  return out;
}

final _separateKeyRe = RegExp(
  r'\banswer\s*key\b|\bkey\s+to\s+(correction|answers)\b|^\s*answers?\s*:?\s*$',
  caseSensitive: false,
  multiLine: true,
);

/// A page that is (or opens) a separate key — "Answer Key", "Answers" — as
/// opposed to a question page with an inline "Correct Answer: B".
bool looksLikeSeparateAnswerKey(String text) => _separateKeyRe.hasMatch(text);

final _answerKeyRe = RegExp(
  r'\banswer\s*key\b|\bkey\s+to\s+(correction|answers)\b|'
  r'^\s*answers?\s*:?\s*$|\bcorrect\s+answer\s*:',
  caseSensitive: false,
  multiLine: true,
);

/// A page that carries answers: a key, an "Answers" section, or inline
/// "Correct Answer: B" lines.
bool looksLikeAnswerKey(String text) => _answerKeyRe.hasMatch(text);

/// Whether a reply was cut off mid-array (MAX_TOKENS), so more items exist.
bool quizResponseTruncated(String text) {
  var cleaned = text.trim();
  if (cleaned.startsWith('```')) {
    cleaned = cleaned
        .replaceFirst(RegExp(r'^```\w*\n?'), '')
        .replaceFirst(RegExp(r'\n?```$'), '')
        .trim();
  }
  final start = cleaned.indexOf('[');
  if (start < 0) return false;
  final end = cleaned.lastIndexOf(']');
  if (end > start) {
    try {
      if (jsonDecode(cleaned.substring(start, end + 1)) is List) return false;
    } catch (_) {}
  }
  return true;
}

/// Parses a document-extraction reply. Malformed items are dropped one by
/// one, never the whole reply.
List<QuizQuestion> parseDocumentQuizQuestions(String text) {
  final out = <QuizQuestion>[];
  for (final item in decodeQuizQuestionArray(text)) {
    if (item is! Map) continue;
    try {
      final q = documentQuestionFromJson(Map<String, dynamic>.from(item));
      if (q != null) out.add(q);
    } catch (e) {
      // One row with the wrong field types must not cost the rows around it.
      debugPrint('Dropped a malformed document-quiz row: $e');
    }
  }
  return out;
}

/// Identical stem and identical options, in order: the same question.
String _dedupKey(QuizQuestion q, {bool unorderedChoices = false}) {
  String norm(String t) => t.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
  final choices = q.choices.map(norm).toList();
  if (unorderedChoices) choices.sort();
  return [norm(q.prompt), ...choices].join('\u0000');
}

final _optionLetter = RegExp(r'^\(?[A-Fa-f][.)]\s+');
final _itemNumber = RegExp(r'^\d{1,3}\s*[.)]\s+');

/// One extracted item, normalised so the quiz UI can take it as-is.
///
/// The model is told the shape, but what it returns for a scanned worksheet
/// is often a near miss: option letters left on ("B. Globe valve"), a
/// correctIndex that disagrees with the accepted answer, a letter ("C") as
/// the answer. Each of those is repaired here rather than losing the item.
/// Returns null when there is nothing answerable.
QuizQuestion? documentQuestionFromJson(Map<String, dynamic> json) {
  final prompt = (json['prompt'] ?? '').toString().trim().replaceFirst(
    _itemNumber,
    '',
  );
  if (prompt.isEmpty) return null;

  final choicesRaw = json['choices'];
  // Where each kept option sat in the model's list. The key ("C", or
  // correctIndex) names a slot in that list, so dropping an empty or null
  // option must not shift which option the key points at.
  final slots = <int>[];
  var choices = <String>[];
  if (choicesRaw is List) {
    for (var i = 0; i < choicesRaw.length; i++) {
      final c = choicesRaw[i];
      if (c is! String && c is! num) continue;
      final text = c.toString().trim();
      if (text.isEmpty) continue;
      slots.add(i);
      choices.add(text);
    }
  }
  // Strip "A." / "b)" only when every option carries one: an option that
  // merely begins with a capital and a full stop ("A. niger") is left alone.
  if (choices.isNotEmpty && choices.every(_optionLetter.hasMatch)) {
    choices = [for (final c in choices) c.replaceFirst(_optionLetter, '')];
  }

  var kind = QuizKind.values.firstWhere(
    (k) => k.name == json['kind'],
    orElse: () =>
        choices.length >= 2 ? QuizKind.multipleChoice : QuizKind.shortAnswer,
  );
  // A lifted question has no marker on a figure, so it cannot be one.
  if (kind == QuizKind.identification) kind = QuizKind.shortAnswer;

  var accepted = (json['acceptedAnswer'] ?? '').toString().trim();
  final correctRaw = json['correctIndex'];
  final rawCorrect =
      correctRaw is num && correctRaw.isFinite ? correctRaw.toInt() : -1;
  var correct = rawCorrect;

  if (kind == QuizKind.trueFalse) {
    final a = accepted.toLowerCase();
    final isTrue = a.startsWith('t')
        ? true
        : a.startsWith('f')
        ? false
        : correct == 0
        ? true
        : correct == 1
        ? false
        : null;
    if (isTrue == null) return null;
    choices = const ['True', 'False'];
    correct = isTrue ? 0 : 1;
    accepted = isTrue ? 'True' : 'False';
  } else if (kind == QuizKind.multipleChoice ||
      kind == QuizKind.problemSolving) {
    if (choices.length < 2) {
      // Options were not readable: still a fair written question.
      if (accepted.isEmpty) return null;
      kind = QuizKind.shortAnswer;
      choices = const [];
      correct = 0;
    } else {
      final byText = _matchChoice(choices, accepted);
      if (byText >= 0) {
        // The answer's text is more reliable than its index: models drift
        // towards 0 when they are unsure, but rarely copy the wrong option.
        correct = byText;
      } else if (RegExp(r'^[A-Fa-f]$').hasMatch(accepted)) {
        // A slot that was dropped stays unanswerable (-1), rather than
        // sliding onto whichever option moved into its place.
        correct = slots.indexOf(accepted.toUpperCase().codeUnitAt(0) - 65);
      } else {
        correct = slots.indexOf(rawCorrect);
      }
      if (correct < 0 || correct >= choices.length) return null;
      accepted = choices[correct];
    }
  } else {
    if (accepted.isEmpty) return null;
    choices = const [];
    correct = 0;
  }

  final origin = (json['answerSource'] ?? '').toString().trim().toLowerCase();
  return QuizQuestion(
    kind: kind,
    prompt: prompt,
    choices: choices,
    correctIndex: correct,
    acceptedAnswer: accepted,
    explanation: (json['explanation'] ?? '').toString().trim(),
    pageIndex: json['pageIndex'] is num ? (json['pageIndex'] as num).toInt() : 0,
    sourceQuote: (json['sourceQuote'] ?? '').toString().trim(),
    // Anything not plainly claimed as the document's own is treated as the
    // model's: wrongly calling an AI answer "from your document" is the
    // mistake that matters.
    answerOrigin: origin == 'document'
        ? QuizAnswerOrigin.document
        : QuizAnswerOrigin.ai,
  );
}

/// The option [answer] names, or -1.
///
/// Exact text first. Only then a looser comparison, which keeps signs —
/// "-5 °C" and "5 °C" must not normalise to the same option — and which
/// overrides the model's index only when exactly one option matches.
int _matchChoice(List<String> choices, String answer) {
  if (answer.isEmpty) return -1;
  final stripped = answer.replaceFirst(_optionLetter, '');
  String exact(String s) =>
      s.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  final e = exact(stripped);
  if (e.isEmpty) return -1;
  final exactHits = [
    for (var i = 0; i < choices.length; i++)
      if (exact(choices[i]) == e) i,
  ];
  if (exactHits.length == 1) return exactHits.single;
  final a = _normSigned(stripped);
  if (a.isEmpty) return -1;
  final hits = [
    for (var i = 0; i < choices.length; i++)
      if (_normSigned(choices[i]) == a) i,
  ];
  return hits.length == 1 ? hits.single : -1;
}

/// [_norm], but a minus sign before a number survives as a word.
String _normSigned(String s) =>
    _norm(s.replaceAll(RegExp(r'[-−–](?=\s*\d)'), ' minus '));

List<QuizSourcePage> compactQuizPages(
  List<SourcePassage> passages, {
  int maxChars = 18000,
}) {
  final out = <QuizSourcePage>[];
  var used = 0;
  for (final p in passages) {
    final kept = [
      for (final raw in p.sentence.split(RegExp(r'(?<=[.?!])\s+')))
        if (isQuizWorthyText(raw)) raw.trim(),
    ].join(' ');
    var text = kept.isNotEmpty ? kept : p.sentence.trim();
    if (text.isEmpty) continue;
    if (isFrontMatterPage(text)) continue;
    if (text.length > 2500) text = text.substring(0, 2500);
    if (used + text.length > maxChars && out.isNotEmpty) break;
    out.add(QuizSourcePage(pageIndex: p.pageIndex, text: text));
    used += text.length;
  }
  return out;
}

// ---------------------------------------------------------------------------
// AI-powered quiz generator (Gemini)
// ---------------------------------------------------------------------------

/// Generates quiz questions using the Gemini AI API.
class AiQuizGenerator {
  AiQuizGenerator(this._gemini, {Random? random})
    : _random = random ?? Random();

  final GeminiService _gemini;
  final Random _random;

  /// Generates from text, page images, or both in one Gemini call.
  Future<List<QuizQuestion>> generate({
    List<QuizSourcePage> textPages = const [],
    List<QuizSourceImage> images = const [],
    required QuizConfig config,
    String? additionalInstructions,
  }) async {
    final result = await _gemini.generateQuiz(
      textPages: textPages,
      images: images,
      questionCount: config.count,
      questionKinds: config.kinds.map(_kindName).toSet(),
      difficulty: _difficultyName(config.difficulty),
      additionalInstructions: additionalInstructions,
    );
    unawaited(
      UserTelemetry.recordAiUsage(
        feature: 'quiz',
        promptTokens: result.promptTokenCount,
        outputTokens: result.candidatesTokenCount,
      ),
    );
    return _parseResponse(result.text, config);
  }

  /// Lifts the questions already in the document, with their answers.
  ///
  /// [truncated] says the reply was cut off mid-array, which is the one sign
  /// that the document holds more questions than came back.
  Future<({List<QuizQuestion> questions, bool truncated})> extractFromDocument({
    List<QuizSourcePage> textPages = const [],
    List<QuizSourceImage> images = const [],
    required int maxQuestions,
    String? additionalInstructions,
  }) async {
    final result = await _gemini.extractDocumentQuiz(
      textPages: textPages,
      images: images,
      maxQuestions: maxQuestions,
      additionalInstructions: additionalInstructions,
    );
    unawaited(
      UserTelemetry.recordAiUsage(
        feature: 'quiz',
        promptTokens: result.promptTokenCount,
        outputTokens: result.candidatesTokenCount,
      ),
    );
    return (
      questions: parseDocumentQuizQuestions(result.text),
      truncated: quizResponseTruncated(result.text),
    );
  }

  /// Generates questions from pre-extracted PDF text.
  Future<List<QuizQuestion>> generateFromText({
    required List<QuizSourcePage> textPages,
    required QuizConfig config,
    String? additionalInstructions,
    List<QuizSourceImage> images = const [],
  }) {
    return generate(
      textPages: textPages,
      images: images,
      config: config,
      additionalInstructions: additionalInstructions,
    );
  }

  /// Generates questions from image bytes (PPT slides, scanned pages).
  Future<List<QuizQuestion>> generateFromImages({
    required List<QuizSourceImage> images,
    required QuizConfig config,
    String? additionalInstructions,
  }) {
    return generate(
      images: images,
      config: config,
      additionalInstructions: additionalInstructions,
    );
  }

  /// Parses the JSON array returned by Gemini into [QuizQuestion] objects.
  List<QuizQuestion> _parseResponse(String text, QuizConfig config) {
    final decoded = decodeQuizQuestionArray(text);
    if (decoded.isEmpty) {
      throw FormatException('Expected JSON array of quiz questions');
    }

    final questions = <QuizQuestion>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      try {
        questions.add(
          _parseQuestion(
            Map<String, dynamic>.from(item),
          ).withShuffledChoices(_random),
        );
      } catch (e) {
        debugPrint('Skipping malformed quiz question: $e');
      }
    }
    return questions;
  }

  QuizQuestion _parseQuestion(Map<String, dynamic> json) {
    final kindStr = json['kind'] as String? ?? 'multipleChoice';
    final kind = QuizKind.values.firstWhere(
      (k) => k.name == kindStr,
      orElse: () => QuizKind.multipleChoice,
    );

    final choices =
        (json['choices'] as List?)?.map((e) => e.toString()).toList() ?? [];

    return QuizQuestion(
      kind: kind,
      prompt: json['prompt'] as String? ?? '',
      choices: choices,
      correctIndex: (json['correctIndex'] as num?)?.toInt() ?? 0,
      acceptedAnswer: json['acceptedAnswer'] as String? ?? '',
      explanation: json['explanation'] as String? ?? '',
      pageIndex: (json['pageIndex'] as num?)?.toInt() ?? 0,
      sourceQuote: (json['sourceQuote'] ?? json['quote'] ?? '')
          .toString()
          .trim(),
      highlight: QuizHighlight.tryParse(
        json['highlight'] ??
            json['bbox'] ??
            json['box'] ??
            json['sourceBox'] ??
            json['sourceRect'],
      ),
    );
  }

  String _kindName(QuizKind kind) => kind.name;

  String _difficultyName(QuizDifficulty d) => switch (d) {
    QuizDifficulty.easy => 'easy',
    QuizDifficulty.medium => 'medium',
    QuizDifficulty.hard => 'hard',
  };
}

// ---------------------------------------------------------------------------
// Local generator (tests only — the quiz UI always uses Gemini)
// ---------------------------------------------------------------------------

/// Builds exam-style questions from extracted PDF text without a network call.
class LocalQuizGenerator {
  LocalQuizGenerator({Random? random}) : _random = random ?? Random();

  final Random _random;

  static final _sentenceSplit = RegExp(r'(?<=[.?!])\s+');
  static final _wordSplit = RegExp(r"[^\w']+");
  static const _stop = {
    'about',
    'after',
    'also',
    'because',
    'before',
    'being',
    'between',
    'could',
    'during',
    'every',
    'from',
    'have',
    'their',
    'there',
    'these',
    'those',
    'through',
    'under',
    'until',
    'using',
    'which',
    'while',
    'with',
    'would',
    'other',
    'into',
    'than',
    'them',
    'then',
    'this',
    'that',
    'what',
    'when',
    'where',
    'your',
    'they',
    'were',
    'been',
    'more',
    'some',
    'such',
    'inside',
    'across',
  };

  List<QuizQuestion> generate({
    required List<SourcePassage> passages,
    required QuizConfig config,
  }) {
    final sentences = <SourcePassage>[];
    for (final passage in passages) {
      for (final raw in passage.sentence.split(_sentenceSplit)) {
        final sentence = raw.trim();
        if (_usable(sentence, config.difficulty)) {
          sentences.add(
            SourcePassage(pageIndex: passage.pageIndex, sentence: sentence),
          );
        }
      }
    }
    if (sentences.isEmpty) return const [];

    sentences.shuffle(_random);
    // Identification is deliberately absent here: this path only has sentences,
    // and an identification item without a figure to point at is unanswerable.
    // Asking for it alone falls back to multiple choice rather than returning
    // an empty quiz.
    // Problem solving is absent for the same reason: there is no formula to
    // work from in a single sentence.
    final kinds = {
      for (final kind in config.kinds)
        if (kind != QuizKind.identification && kind != QuizKind.problemSolving)
          kind,
    };
    final kindList = (kinds.isEmpty ? {QuizKind.multipleChoice} : kinds)
        .toList();
    final out = <QuizQuestion>[];
    final used = <String>{};

    var i = 0;
    while (out.length < config.count && i < sentences.length * 4) {
      final source = sentences[i % sentences.length];
      i++;
      if (!used.add(source.sentence.toLowerCase())) continue;
      final kind = kindList[out.length % kindList.length];
      final question = switch (kind) {
        QuizKind.multipleChoice => _multipleChoice(source, sentences),
        QuizKind.trueFalse => _trueFalse(source, sentences),
        QuizKind.shortAnswer => _shortAnswer(source),
        // Unreachable — filtered out of kindList above.
        QuizKind.identification || QuizKind.problemSolving => null,
      };
      if (question != null && isExamStyleQuestion(question)) out.add(question);
    }
    return out;
  }

  bool _usable(String sentence, QuizDifficulty difficulty) {
    if (!isQuizWorthyText(sentence)) return false;
    final words = sentence.split(RegExp(r'\s+'));
    final (minW, maxW) = switch (difficulty) {
      QuizDifficulty.easy => (6, 22),
      QuizDifficulty.medium => (8, 32),
      QuizDifficulty.hard => (10, 40),
    };
    return words.length >= minW && words.length <= maxW;
  }

  QuizQuestion? _multipleChoice(
    SourcePassage source,
    List<SourcePassage> pool,
  ) {
    final topic = _topic(source.sentence);
    if (topic == null || isGenericAnswer(topic)) return null;
    final trueClaim = capitalizeSentence(_asClaim(source.sentence));
    if (_wordCount(trueClaim) < 8) return null;

    final falseClaims = <String>{};
    for (final other in pool) {
      final otherTopic = _topic(other.sentence);
      if (otherTopic == null) continue;
      if (otherTopic.toLowerCase() == topic.toLowerCase()) continue;
      final swapped = capitalizeSentence(
        _asClaim(
          source.sentence.replaceFirst(
            RegExp(RegExp.escape(topic), caseSensitive: false),
            otherTopic,
          ),
        ),
      );
      if (swapped.toLowerCase() == trueClaim.toLowerCase()) continue;
      if (_wordCount(swapped) < 8) continue;
      falseClaims.add(swapped);
      if (falseClaims.length >= 3) break;
    }
    if (falseClaims.length < 3) return null;

    final options = [...falseClaims.take(3), trueClaim]..shuffle(_random);
    const stems = [
      'What is the correct statement?',
      'What does the material state?',
      'When is this description accurate?',
      'Where does this fact belong?',
      'Why is this the right description?',
    ];
    return QuizQuestion(
      kind: QuizKind.multipleChoice,
      prompt: stems[_random.nextInt(stems.length)],
      choices: options,
      correctIndex: options.indexOf(trueClaim),
      acceptedAnswer: trueClaim,
      explanation:
          'Fact: ${capitalizeSentence(_asClaim(source.sentence))} '
          'See page ${source.pageIndex + 1}.',
      pageIndex: source.pageIndex,
    );
  }

  QuizQuestion? _trueFalse(SourcePassage source, List<SourcePassage> pool) {
    final topic = _topic(source.sentence);
    var statement = capitalizeSentence(source.sentence);
    var correctTrue = true;
    if (_random.nextBool() && topic != null) {
      final others = pool
          .map((p) => _topic(p.sentence))
          .whereType<String>()
          .where((t) => t.toLowerCase() != topic.toLowerCase())
          .toList();
      if (others.isNotEmpty) {
        final wrong = others[_random.nextInt(others.length)];
        statement = capitalizeSentence(
          source.sentence.replaceFirst(
            RegExp(RegExp.escape(topic), caseSensitive: false),
            wrong,
          ),
        );
        correctTrue = false;
      }
    }
    return QuizQuestion(
      kind: QuizKind.trueFalse,
      prompt: _asClaim(statement),
      choices: const ['True', 'False'],
      correctIndex: correctTrue ? 0 : 1,
      acceptedAnswer: correctTrue ? 'True' : 'False',
      explanation: _explain(
        source,
        'Fact: ${capitalizeSentence(_asClaim(source.sentence))}',
      ),
      pageIndex: source.pageIndex,
    );
  }

  QuizQuestion? _shortAnswer(SourcePassage source) {
    final topic = _topic(source.sentence);
    final fact = _factAfterTopic(source.sentence, topic);
    if (topic == null || fact == null) return null;
    if (isGenericAnswer(topic)) return null;
    final answer = titleCaseTerm(topic);
    final claim = capitalizeSentence(_asClaim(fact));
    final prompt = switch (_random.nextInt(4)) {
      0 => 'What do you call the following?\n\n$claim',
      1 => 'What is the term for this description?\n\n$claim',
      2 => 'What are we referring to here?\n\n$claim',
      _ => 'What term does the material describe as follows?\n\n$claim',
    };
    return QuizQuestion(
      kind: QuizKind.shortAnswer,
      prompt: prompt,
      choices: const [],
      correctIndex: 0,
      acceptedAnswer: answer,
      explanation:
          'Fact: $answer is known as the structure that does this because '
          '$claim '
          'See page ${source.pageIndex + 1}.',
      pageIndex: source.pageIndex,
    );
  }

  int _wordCount(String raw) =>
      raw.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;

  String _explain(SourcePassage source, String fact) {
    return '${capitalizeSentence(fact)} '
        'See page ${source.pageIndex + 1} of the material.';
  }

  String? _topic(String sentence) {
    final tokens = sentence.split(RegExp(r'\s+'));
    final start = <String>[];
    for (final token in tokens) {
      final word = token.replaceAll(_wordSplit, '');
      if (word.isEmpty) continue;
      if (_looksLikeVerb(word)) break;
      final lower = word.toLowerCase();
      if (_stop.contains(lower)) {
        if (start.isEmpty) continue;
        break;
      }
      start.add(word);
      if (start.length >= 3) break;
    }
    if (start.isEmpty) return null;
    return start.join(' ');
  }

  bool _looksLikeVerb(String word) {
    return RegExp(
      r'^(is|are|was|were|be|been|being|has|have|had|does|do|did|'
      r'can|may|might|should|must|will|would|'
      r'cause[sd]?|include[sd]?|contain[sd]?|consist[s]?|'
      r'produce[sd]?|prevent[sd]?|inhibit[sd]?|bind[s]?|bound|'
      r'encode[sd]?|occur[s]?|lead[s]?|allow[s]?|require[sd]?|'
      r'involve[sd]?|mean[s]?|called|used|found|located|'
      r'composed|responsible|generate[sd]?|synthesi[sz]e[sd]?|'
      r'package[sd]?|digest[s]?|store[sd]?|control[s]?|'
      r'transport[s]?|function[s]?|act[s]?)$',
      caseSensitive: false,
    ).hasMatch(word);
  }

  String _asClaim(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return text;
    if (RegExp(r'[.?!]$').hasMatch(text)) return text;
    return '$text.';
  }

  String? _factAfterTopic(String sentence, String? topic) {
    if (topic == null) return null;
    final match = RegExp(
      '${RegExp.escape(topic)}\\s+',
      caseSensitive: false,
    ).firstMatch(sentence);
    if (match == null) return null;
    var fact = sentence.substring(match.end).trim();
    fact = fact.replaceAll(RegExp(r'[.?!]+$'), '');
    final words = fact.split(RegExp(r'\s+'));
    if (words.length < 4) return null;
    return fact;
  }
}

/// Grades a short-answer string against the accepted term.
///
/// A numeric answer is compared as a value and a unit: substring matching
/// turned "0.5 in" into "0 5 in" and accepted "5 in". Written definitions
/// keep the loose term match.
bool answersMatch(String written, String accepted) {
  final key = parseNumericAnswer(accepted);
  if (key != null) {
    final given = parseNumericAnswer(written);
    if (given == null) return false;
    final scale = max(key.value.abs(), given.value.abs());
    final tolerance = scale == 0 ? 1e-12 : 1e-9 * scale;
    if ((given.value - key.value).abs() > tolerance) return false;
    return given.unit.isEmpty ||
        key.unit.isEmpty ||
        _unitsMatch(given.unit, key.unit);
  }
  final a = _norm(written);
  final b = _norm(accepted);
  if (a.isEmpty) return false;
  return a == b || b.contains(a) || a.contains(b);
}

/// Grades a calculation from its final answer and the intermediate results in
/// the generated worked solution. Missing solution steps retain answer-only
/// grading, so older history and sparse model responses remain compatible.
QuizAnswer gradeProblemSolution({
  required String written,
  required String accepted,
  required String explanation,
}) {
  final steps = RegExp(
    r'^Step\s+\d+\s*:\s*.*?=\s*([^=\n]+)$',
    multiLine: true,
    caseSensitive: false,
  ).allMatches(explanation).map((m) => m.group(1)!.trim()).toList();
  final lines = written.trim().split(RegExp(r'\r?\n'));
  final finalAnswer = lines.isEmpty ? '' : lines.last.trim();
  final correct = answersMatch(finalAnswer, accepted);
  if (steps.isEmpty) {
    return QuizAnswer(choiceIndex: null, written: written, correct: correct);
  }
  final work = written.toLowerCase().replaceAll(',', '');
  final correctSteps = steps.where((step) {
    final normalized = step.toLowerCase().replaceAll(',', '');
    return normalized.isNotEmpty && work.contains(normalized);
  }).length;
  final score = (correctSteps + (correct ? 1 : 0)) / (steps.length + 1);
  return QuizAnswer(
    choiceIndex: null,
    written: written,
    correct: correct && correctSteps == steps.length,
    score: score,
  );
}

final _numericAnswer = RegExp(
  r'^\s*([-+−]?(?:\d{1,3}(?:,\d{3})+|\d+)?(?:\.\d+)?(?:[eE][-+]?\d+)?)'
  // A fraction ("1/2") or a mixed number ("1 1/2"), read before the unit so
  // "/2 in" is never taken for one.
  r'(?:\s+(\d+)\s*/\s*(\d+)|\s*/\s*(\d+(?:\.\d+)?))?'
  r'\s*(.*?)\s*\.?\s*$',
);

/// A number with an optional unit after it ("0.50 in", "-5 °C", "1,200 N").
/// Null when the text does not start with a number, or the rest is prose.
({double value, String unit})? parseNumericAnswer(String text) {
  final m = _numericAnswer.firstMatch(text);
  if (m == null) return null;
  final number = m.group(1)!.replaceAll('−', '-').replaceAll(',', '');
  if (!RegExp(r'\d').hasMatch(number)) return null;
  var value = double.tryParse(number);
  if (value == null) return null;
  if (m.group(4) case final denominator?) {
    final d = double.parse(denominator);
    if (d == 0) return null;
    value /= d;
  } else if (m.group(2) != null) {
    final d = double.parse(m.group(3)!);
    if (d == 0) return null;
    final part = double.parse(m.group(2)!) / d;
    value += value.isNegative || number.startsWith('-') ? -part : part;
  }
  final unit = m.group(5)!.trim().replaceAll(RegExp(r'\s+'), ' ');
  // "5 is the number of..." is a sentence, not a unit.
  if (unit.split(' ').length > 3) return null;
  return (value: value, unit: unit);
}

/// Units equal ignoring case, except a first letter that differs only in
/// case: that is where SI prefixes live, and "MW" is not "mW".
bool _unitsMatch(String a, String b) {
  if (a == b) return true;
  if (a.toLowerCase() != b.toLowerCase()) return false;
  return a.isEmpty || b.isEmpty || a[0] == b[0];
}

String _norm(String s) =>
    s.toLowerCase().replaceAll(RegExp(r"[^\w]+"), ' ').trim();

/// Pulls a JSON array of question objects out of Gemini output.
///
/// Thinking models often hit MAX_TOKENS mid-array. The last object is
/// incomplete; every complete `{...}` before that is still usable.
List<dynamic> decodeQuizQuestionArray(String text) {
  var cleaned = text.trim();
  if (cleaned.startsWith('```')) {
    cleaned = cleaned
        .replaceFirst(RegExp(r'^```\w*\n?'), '')
        .replaceFirst(RegExp(r'\n?```$'), '')
        .trim();
  }
  final start = cleaned.indexOf('[');
  if (start < 0) return const [];

  final end = cleaned.lastIndexOf(']');
  if (end > start) {
    try {
      final decoded = jsonDecode(cleaned.substring(start, end + 1));
      if (decoded is List && decoded.isNotEmpty) return decoded;
    } catch (_) {}
  }

  // The end of the last complete element, found by walking the JSON: a
  // literal "}" inside an unfinished string is text, not a boundary.
  final slice = cleaned.substring(start);
  var depth = 0;
  var inString = false;
  var escaped = false;
  var lastComplete = -1;
  for (var i = 0; i < slice.length; i++) {
    final c = slice[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == '\\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '[' || c == '{') {
      depth++;
    } else if (c == ']' || c == '}') {
      depth--;
      if (depth == 1) lastComplete = i;
      if (depth <= 0) break;
    }
  }
  if (lastComplete < 0) return const [];
  try {
    final decoded = jsonDecode('${slice.substring(0, lastComplete + 1)}]');
    if (decoded is List) return decoded;
  } catch (_) {}
  return const [];
}
