/// Grading for identification items.
///
/// Short answers are matched loosely (`answersMatch` accepts either string
/// containing the other), which is fine for a sentence-length answer and wrong
/// for naming a part: "cell" contains nothing of the meaning of "cell
/// membrane", and accepting it rewards the student for naming the whole when
/// they were asked about a part. A merely related answer must not pass.
///
/// So this is stricter, in steps, each cheap and local:
///   1. normalise (case, punctuation, articles, simple plurals);
///   2. exact match against the answer and its synonyms;
///   3. same words in any order;
///   4. a small spelling slip, unless that slip names a different structure;
///   5. only when the answer is a shortening or an elaboration of the key —
///      "Golgi" for "Golgi apparatus", "left ventricle" for "ventricle" — is
///      the verdict [GradeVerdict.undecided], and only then is the model asked.
///
/// Pure Dart; the model call itself lives with the caller.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'identification_models.dart';
import 'quiz_models.dart' show QuizAnswer, QuizPartAnswer;

enum GradeVerdict { correct, incorrect, undecided }

const _dropWords = {'the', 'a', 'an', 'of'};

/// Heads that a textbook often drops: "Golgi" for "Golgi apparatus". A
/// missing head is worth asking about; a missing *discriminating* word —
/// "cell" for "cell membrane" — is simply wrong.
const _genericHeads = {
  'apparatus', 'body', 'bodies', 'complex', 'gland', 'bone', 'muscle',
  'nerve', 'artery', 'vein', 'organ', 'organelle', 'structure', 'region',
  'process', 'tissue', 'duct', 'canal', 'cavity', 'layer', 'zone', 'area',
  'part', 'cell', 'system', 'tract', 'lobe', 'node', 'fiber', 'fibre',
};

/// Pairs one letter apart that name different things. A spelling allowance
/// must never turn one into the other.
const _confusable = [
  {'ileum', 'ilium'},
  {'abduction', 'adduction'},
  {'abductor', 'adductor'},
  {'afferent', 'efferent'},
  {'malleus', 'malleolus'},
  {'perineum', 'peritoneum'},
  {'mitosis', 'meiosis'},
  {'ureter', 'urethra'},
];

const _diacritics = {
  'á': 'a', 'à': 'a', 'â': 'a', 'ä': 'a', 'ã': 'a', 'å': 'a', 'æ': 'ae',
  'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e', 'í': 'i', 'ì': 'i', 'î': 'i',
  'ï': 'i', 'ó': 'o', 'ò': 'o', 'ô': 'o', 'ö': 'o', 'õ': 'o', 'œ': 'oe',
  'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u', 'ñ': 'n', 'ç': 'c',
};

String _singular(String w) {
  if (w.length <= 3) return w;
  if (w.endsWith('ies') && w.length > 4) return '${w.substring(0, w.length - 3)}y';
  if (w.endsWith('ae') && w.length > 4) return w.substring(0, w.length - 1);
  if (RegExp(r'(sses|xes|ches|shes)$').hasMatch(w)) {
    return w.substring(0, w.length - 2);
  }
  if (w.endsWith('s') &&
      !w.endsWith('ss') &&
      !w.endsWith('us') &&
      !w.endsWith('is')) {
    return w.substring(0, w.length - 1);
  }
  return w;
}

final _nonWord = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

/// Lower-cased words with articles, punctuation and plurals removed.
///
/// Letters outside a–z are kept, not stripped: "α cells" and "β cells" are
/// different structures, and stripping both Greek letters graded one as the
/// other. Common Latin diacritics are folded so "Golgi" matches "Gólgi".
///
/// The Worker's `normalizeTerm` (worker/src/ai/identification-art.ts) must
/// stay in step with this: a part the app accepts as named in the source and
/// the Worker then refuses stops the diagram.
List<String> answerTokens(String raw) {
  var s = raw.toLowerCase().replaceAll('&', ' and ');
  final buf = StringBuffer();
  for (final ch in s.split('')) {
    buf.write(_diacritics[ch] ?? ch);
  }
  s = buf.toString().replaceAll(_nonWord, ' ').trim();
  if (s.isEmpty) return const [];
  return [
    for (final w in s.split(' '))
      if (w.isNotEmpty && !_dropWords.contains(w)) _singular(w),
  ];
}

String normalizeAnswer(String raw) => answerTokens(raw).join(' ');

/// The answer and every form it may be written in.
///
/// Derived forms cover what textbooks print: "Endoplasmic reticulum (ER)"
/// accepts both halves, and "Ductus deferens / vas deferens" either side.
Set<String> acceptedForms(IdentificationTarget target) {
  final out = <String>{};
  void add(String s) {
    final n = normalizeAnswer(s);
    if (n.isNotEmpty) out.add(n);
  }

  for (final raw in [target.answer, ...target.synonyms]) {
    add(raw);
    final paren = RegExp(r'^(.*?)\(([^)]+)\)\s*$').firstMatch(raw.trim());
    if (paren != null) {
      add(paren.group(1)!);
      add(paren.group(2)!);
    }
    for (final part in raw.split(RegExp(r'\s*(?:/|;|\bor\b)\s*'))) {
      add(part);
    }
  }
  return out;
}

/// Optimal string alignment distance (Damerau–Levenshtein, adjacent swaps).
int editDistance(String a, String b) {
  if (a == b) return 0;
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  final d = List.generate(a.length + 1, (_) => List<int>.filled(b.length + 1, 0));
  for (var i = 0; i <= a.length; i++) {
    d[i][0] = i;
  }
  for (var j = 0; j <= b.length; j++) {
    d[0][j] = j;
  }
  for (var i = 1; i <= a.length; i++) {
    for (var j = 1; j <= b.length; j++) {
      final cost = a[i - 1] == b[j - 1] ? 0 : 1;
      var v = math.min(
        math.min(d[i - 1][j] + 1, d[i][j - 1] + 1),
        d[i - 1][j - 1] + cost,
      );
      if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
        v = math.min(v, d[i - 2][j - 2] + 1);
      }
      d[i][j] = v;
    }
  }
  return d[a.length][b.length];
}

/// How many slips a word of this length is allowed. Short words get none:
/// at four letters one edit is a quarter of the word.
int spellingAllowance(String normalized) {
  final len = normalized.replaceAll(' ', '').length;
  if (len < 5) return 0;
  if (len < 9) return 1;
  return 2;
}

bool _isConfusable(String a, String b) {
  final ta = a.split(' ').toSet(), tb = b.split(' ').toSet();
  for (final pair in _confusable) {
    final first = pair.first, second = pair.last;
    if ((ta.contains(first) && tb.contains(second)) ||
        (ta.contains(second) && tb.contains(first))) {
      return true;
    }
  }
  return false;
}

/// Grades one typed answer against one target.
///
/// [otherAnswers] are the other parts on the same picture: a typo that lands
/// nearer one of them than the asked answer is that other answer, not a slip.
GradeVerdict gradeWrittenTarget(
  String written,
  IdentificationTarget target, {
  Iterable<String> otherAnswers = const [],
}) {
  final w = normalizeAnswer(written);
  if (w.isEmpty) return GradeVerdict.incorrect;
  final forms = acceptedForms(target);
  final others = {
    for (final o in otherAnswers) normalizeAnswer(o),
  }..removeAll(forms);
  // Naming a different part on the same picture is wrong however close the
  // spelling is.
  if (others.contains(w)) return GradeVerdict.incorrect;

  var verdict = GradeVerdict.incorrect;
  final wTokens = w.split(' ').toSet();
  for (final f in forms) {
    if (w == f) return GradeVerdict.correct;
    final fTokens = f.split(' ').toSet();
    if (wTokens.length == fTokens.length && wTokens.containsAll(fTokens)) {
      return GradeVerdict.correct;
    }
    // Each edit changes the length by at most one, so a length gap past
    // the allowance already rules the pair out — checked before the edit
    // matrix is allocated, since the field takes pasted text of any length.
    final allowance = spellingAllowance(f);
    final distance = (w.length - f.length).abs() > allowance
        ? allowance + 1
        : editDistance(w, f);
    if (distance <= allowance &&
        w.length >= 2 &&
        w.substring(0, 2) == f.substring(0, math.min(2, f.length)) &&
        !_isConfusable(w, f) &&
        !others.any(
          (o) => (w.length - o.length).abs() <= distance && editDistance(w, o) <= distance,
        )) {
      return GradeVerdict.correct;
    }
    if (wTokens.length < fTokens.length && fTokens.containsAll(wTokens)) {
      final missing = fTokens.difference(wTokens);
      if (missing.every(_genericHeads.contains)) verdict = GradeVerdict.undecided;
    } else if (wTokens.length > fTokens.length && wTokens.containsAll(fTokens)) {
      // More specific than the key: might be right ("left ventricle" where
      // only one ventricle is drawn), might name the wrong side.
      verdict = GradeVerdict.undecided;
    }
  }
  return verdict;
}

/// Whether a tap at ([x], [y]) finds [target].
///
/// A tap that lies squarely inside a *different* part is wrong, even if it
/// falls within the asked part's tolerance or where the two overlap: slack
/// is for an imprecise finger, not for the neighbouring structure, and one
/// ambiguous tap must not answer two parts.
bool gradeTap(
  IdentificationItem item,
  IdentificationTarget target,
  double x,
  double y, {
  double aspect = 1,
}) {
  if (!target.region.hit(x, y, aspect: aspect, tolerance: item.tolerance)) {
    return false;
  }
  // Squarely on another part too (two boxes may overlap a little): the tap
  // is ambiguous, and must not earn the mark for both parts at once.
  for (final other in item.targets) {
    if (other.id == target.id) continue;
    if (other.region.hit(x, y, aspect: aspect)) return false;
  }
  return true;
}

/// Fraction of [parts] that were right. Parts are graded independently.
double partialScore(Iterable<bool> parts) {
  final list = parts.toList();
  if (list.isEmpty) return 0;
  return list.where((p) => p).length / list.length;
}

/// The prompt for the rare undecided case. It names the picture's other parts
/// so "related but different" is judged against what is actually drawn.
String semanticGradePrompt({
  required String written,
  required IdentificationTarget target,
  Iterable<String> otherAnswers = const [],
  String context = '',
}) {
  final others = otherAnswers.where((o) => o != target.answer).toList();
  return [
    'You grade one answer on a labelled-diagram quiz. Be strict.',
    'The marked part is: "${target.answer}".',
    if (target.synonyms.isNotEmpty)
      'Accepted synonyms: ${target.synonyms.map((s) => '"$s"').join(', ')}.',
    if (others.isNotEmpty)
      'Other parts on the same diagram: ${others.map((s) => '"$s"').join(', ')}.',
    if (context.trim().isNotEmpty) 'From the source: ${context.trim()}',
    'The student wrote: "$written".',
    'Accept only if it names the same structure (a standard abbreviation or '
        'a common short form counts). Reject an answer that names a related, '
        'larger, smaller, or neighbouring structure, or the wrong side.',
    'Reply with JSON only: {"correct": true} or {"correct": false}.',
  ].join('\n');
}

/// Reads the model's verdict. Anything unclear is a no: an unparseable reply
/// must never award a mark.
bool parseSemanticGrade(String text) {
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  if (start < 0 || end <= start) return false;
  try {
    final decoded = jsonDecode(text.substring(start, end + 1));
    return decoded is Map && decoded['correct'] == true;
  } catch (_) {
    return false;
  }
}

/// What the student has entered on an identification item so far.
///
/// Held outside the widget so a per-question timer running out can still
/// grade what was typed or tapped, like the written kinds do.
/// How long a submitted answer waits for the model's verdict before its
/// local grade stands. Used by Check itself and by the quiz timer.
const Duration kPendingGradeWait = Duration(seconds: 8);

class IdentificationDraft {
  /// Typed answers by target id (markers, written).
  final Map<String, String> written = {};

  /// Hotspot taps in order; tap i answers the i-th asked part.
  final List<({double x, double y})> taps = [];

  /// The displayed image's width / height, for circle and tolerance tests.
  double aspect = 1;

  /// The answer the student submitted with Check, while its grading (which
  /// may ask the model) is still running. A timer running out then waits for
  /// it instead of re-grading the draft and discarding the verdict.
  Future<QuizAnswer>? pending;

  /// The local grade of what was submitted, used if [pending] does not finish
  /// in time.
  QuizAnswer? submittedLocal;

  void submit(QuizAnswer local, Future<QuizAnswer> grading) {
    submittedLocal = local;
    pending = grading;
  }

  void clear() {
    written.clear();
    taps.clear();
    pending = null;
    submittedLocal = null;
  }
}

/// Grades every asked part of [item] independently.
///
/// Returns the parts and the ids whose typed answer was
/// [GradeVerdict.undecided]: those are marked wrong here, and the caller may
/// ask the model and flip them with [settleUndecided].
({List<QuizPartAnswer> parts, List<String> undecided}) gradeDraft(
  IdentificationItem item,
  IdentificationDraft draft,
) {
  final asked = item.askedTargets;
  final parts = <QuizPartAnswer>[];
  final undecided = <String>[];
  for (var i = 0; i < asked.length; i++) {
    final target = asked[i];
    if (item.mode == IdentificationMode.hotspot) {
      final tap = i < draft.taps.length ? draft.taps[i] : null;
      parts.add(QuizPartAnswer(
        targetId: target.id,
        correct: tap != null &&
            gradeTap(item, target, tap.x, tap.y, aspect: draft.aspect),
        x: tap?.x,
        y: tap?.y,
      ));
      continue;
    }
    final written = (draft.written[target.id] ?? '').trim();
    final verdict = gradeWrittenTarget(
      written,
      target,
      otherAnswers: [
        for (final t in item.targets)
          if (t.id != target.id) t.answer,
      ],
    );
    if (verdict == GradeVerdict.undecided) undecided.add(target.id);
    parts.add(QuizPartAnswer(
      targetId: target.id,
      correct: verdict == GradeVerdict.correct,
      written: written,
    ));
  }
  return (parts: parts, undecided: undecided);
}

/// Flips the parts the model accepted.
List<QuizPartAnswer> settleUndecided(
  List<QuizPartAnswer> parts,
  Set<String> accepted,
) => [
  for (final p in parts)
    accepted.contains(p.targetId)
        ? QuizPartAnswer(
            targetId: p.targetId,
            correct: true,
            written: p.written,
            x: p.x,
            y: p.y,
          )
        : p,
];

/// The question's answer from its graded parts. `correct` means every part.
QuizAnswer answerFromParts(List<QuizPartAnswer> parts) {
  final score = partialScore(parts.map((p) => p.correct));
  return QuizAnswer(
    choiceIndex: null,
    written: parts.length == 1
        ? parts.single.written
        : parts.map((p) => p.written ?? '').join(' · '),
    correct: parts.isNotEmpty && parts.every((p) => p.correct),
    score: parts.length > 1 ? score : null,
    parts: parts,
  );
}
