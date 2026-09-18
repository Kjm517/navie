/// Reads a figure that names its parts in a caption key rather than on the
/// drawing.
///
/// This is the commonest shape in a real textbook plate: the artwork carries
/// only callout numbers, and underneath it says
/// `1 — cytolemma; 2 — pinocytotic vesicles; 3 — cytocenter; …`. The other
/// harvester in [figure_labels] cannot see any of it — there are no words on
/// the figure to read, only digits, which it rejects — so exactly the pages
/// worth quizzing produced nothing.
///
/// Here the question, the answer and the marker are all printed: the digit is
/// on the drawing with its own box, and the key says what it means. Nothing is
/// inferred and no model is involved.
library;

import 'dart:math' as math;

import '../search/pdf_text_line.dart';
import 'quiz_models.dart';
import 'quiz_quality.dart';

/// A callout number printed on the artwork.
class FigureCallout {
  const FigureCallout({required this.number, required this.box});

  final int number;
  final QuizHighlight box;

  @override
  String toString() => 'FigureCallout($number)';
}

/// A bare number, which is what a callout looks like in the text layer.
final _calloutText = RegExp(r'^\s*(\d{1,2})\s*[.)]?\s*$');

/// `7 — nucleus`, in any of the dashes a typesetter might use.
///
/// Not anchored to the start: the first entry of a key follows the caption on
/// the same line — "Fig. 2. Ultramicroscopic structure of the cell. 1 —
/// cytolemma" — and anchoring lost it every time.
final _entry = RegExp(r'(\d{1,2})\s*[—–−-]\s*(.+)$');

/// Longest a key entry can be and still be something a student can type.
///
/// Keys mix names with descriptions — "6 — connection between the perinuclear
/// space and endoplasmic reticulum" is a true answer to a question nobody can
/// answer. Asking only the nameable ones is the difference between a quiz and
/// a transcription exercise.
const int _maxAnswerLength = 40;

/// Fewest entries that make a key rather than a coincidence in prose.
const int _minEntries = 3;

/// The callout numbers printed inside [region].
///
/// [slack] is generous because callouts sit at the ends of leader lines, just
/// outside the artwork as often as on it.
List<FigureCallout> calloutsInside(
  QuizHighlight region,
  List<PdfTextLine> lines, {
  double slack = 0.06,
}) {
  final left = region.x - slack;
  final top = region.y - slack;
  final right = region.x + region.w + slack;
  final bottom = region.y + region.h + slack;

  final out = <FigureCallout>[];
  final seen = <int>{};
  for (final line in lines) {
    final match = _calloutText.firstMatch(line.text);
    if (match == null) continue;
    if (line.x < left ||
        line.y < top ||
        line.x + line.w > right ||
        line.y + line.h > bottom) {
      continue;
    }
    // A wide box is a page number in a running head, or a stray table cell.
    if (line.w > 0.06) continue;
    final number = int.tryParse(match.group(1)!);
    if (number == null || number < 1 || number > 40) continue;
    // The same number twice means this is not a single keyed figure — two
    // plates on one page, or a numbered list. Neither is answerable.
    if (!seen.add(number)) continue;
    out.add(
      FigureCallout(
        number: number,
        box: QuizHighlight(
          x: line.x,
          y: line.y,
          w: line.w,
          h: line.h,
          precise: true,
        ),
      ),
    );
  }
  out.sort((a, b) => a.number.compareTo(b.number));
  return out;
}

/// Parses `1 — name; 2 — name; …` out of a figure's caption.
///
/// The caption arrives as however many lines it wrapped onto, and entries run
/// across those breaks, so the lines are rejoined before being split on the
/// semicolons that actually separate entries.
Map<int, String> parseFigureLegend(List<PdfTextLine> lines) {
  if (lines.isEmpty) return const {};
  final ordered = [...lines]..sort((a, b) {
      final byRow = a.y.compareTo(b.y);
      return byRow != 0 ? byRow : a.x.compareTo(b.x);
    });
  final joined = ordered.map((l) => l.text.trim()).join(' ');

  final out = <int, String>{};
  for (final part in joined.split(RegExp(r'[;\n]'))) {
    final match = _entry.firstMatch(part);
    if (match == null) continue;
    final number = int.tryParse(match.group(1)!);
    if (number == null || number < 1 || number > 40) continue;
    final term = _cleanTerm(match.group(2)!);
    if (term.isEmpty) continue;
    // First wins: a key is read top to bottom, and a number repeated later is
    // the body text below the caption running on.
    out.putIfAbsent(number, () => term);
  }
  return out.length >= _minEntries ? out : const {};
}

String _cleanTerm(String raw) {
  var term = raw.trim();
  // Captions end in a full stop; entries do not otherwise carry one.
  term = term.replaceAll(RegExp(r'[.,;]+$'), '').trim();
  return term;
}

/// True when [term] is worth asking for: a name, not a sentence.
bool isAnswerableTerm(String term) {
  if (term.isEmpty || term.length > _maxAnswerLength) return false;
  if (!RegExp(r'[A-Za-z]').hasMatch(term)) return false;
  if (isGenericAnswer(term)) return false;
  // "connection between the …" — a description, however short.
  if (RegExp(r'^\s*(connection|relation|area|part|view|detail)\b',
          caseSensitive: false)
      .hasMatch(term)) {
    return false;
  }
  return term.split(RegExp(r'\s+')).length <= 5;
}

/// The crop to show: the artwork, widened to take in the callouts.
///
/// The numbers sit outside the drawing on their leader lines, so a crop of the
/// artwork alone cuts off the very thing being pointed at.
QuizHighlight calloutRegion(
  QuizHighlight region,
  List<FigureCallout> callouts, {
  double pad = 0.012,
}) {
  var left = region.x;
  var top = region.y;
  var right = region.x + region.w;
  var bottom = region.y + region.h;
  for (final callout in callouts) {
    left = math.min(left, callout.box.x);
    top = math.min(top, callout.box.y);
    right = math.max(right, callout.box.x + callout.box.w);
    bottom = math.max(bottom, callout.box.y + callout.box.h);
  }
  final x = (left - pad).clamp(0.0, 1.0);
  final y = (top - pad).clamp(0.0, 1.0);
  return QuizHighlight(
    x: x,
    y: y,
    w: (right + pad).clamp(0.0, 1.0) - x,
    h: (bottom + pad).clamp(0.0, 1.0) - y,
    precise: true,
  );
}

/// Builds one question per callout the key explains.
///
/// [hide] are boxes that must be covered because they would give the answer
/// away — the key itself, when it falls inside the crop.
List<QuizQuestion> identificationFromLegend(
  int pageIndex,
  List<FigureCallout> callouts,
  Map<int, String> legend, {
  required QuizHighlight region,
  List<QuizHighlight> hide = const [],
  int max = 8,
}) {
  if (callouts.isEmpty || legend.isEmpty) return const [];

  // A term used for two different numbers cannot be marked right or wrong
  // fairly — the same answer is correct for a callout the student was not
  // asked about.
  final counts = <String, int>{};
  for (final term in legend.values) {
    final key = term.toLowerCase();
    counts[key] = (counts[key] ?? 0) + 1;
  }

  final out = <QuizQuestion>[];
  for (final callout in callouts) {
    if (out.length >= max) break;
    final term = legend[callout.number];
    if (term == null) continue;
    if (!isAnswerableTerm(term)) continue;
    if ((counts[term.toLowerCase()] ?? 0) > 1) continue;
    out.add(
      QuizQuestion(
        kind: QuizKind.identification,
        prompt: 'What is labelled ${callout.number} on this figure?',
        choices: const [],
        correctIndex: 0,
        acceptedAnswer: term,
        explanation:
            'The key under the figure on page ${pageIndex + 1} reads '
            '"${callout.number} — $term". Working back from the number to the '
            'structure is what the plate is for.',
        pageIndex: pageIndex,
        highlight: callout.box,
        figure: QuizFigure(
          region: region,
          erase: hide,
          targetIndex: 0,
          mark: callout.box,
        ),
      ),
    );
  }
  return out;
}

/// The callout number for [answer], when the plate's key names it.
///
/// This is the trick that makes a model-written identification item safe: the
/// model is good at saying *what* a structure is and unreliable at saying
/// *where*. The book is the other way round. Matching the model's answer
/// against the printed key takes the half each is good at, and the marker
/// ends up on a number the typesetter placed.
QuizHighlight? calloutForAnswer(
  String answer,
  List<PdfTextLine> lines,
  List<QuizHighlight> regions,
) {
  final wantedText = normaliseTerm(answer);
  if (wantedText.isEmpty) return null;
  final legend = parseFigureLegend(lines);
  if (legend.isEmpty) return null;

  int? wanted;
  for (final entry in legend.entries) {
    if (normaliseTerm(entry.value) == wantedText) {
      // The same name against two numbers cannot be told apart, so neither is
      // safe to point at.
      if (wanted != null) return null;
      wanted = entry.key;
    }
  }
  if (wanted == null) return null;

  for (final region in regions) {
    for (final callout in calloutsInside(region, lines)) {
      if (callout.number == wanted) return callout.box;
    }
  }
  return null;
}

/// Strips the case, punctuation and bracketed asides that stop two spellings
/// of the same name from matching. It does not attempt to be clever: near
/// misses should fail, because a near miss is a different structure.
String normaliseTerm(String raw) => raw
    .toLowerCase()
    .replaceAll(RegExp(r'\([^)]*\)'), ' ')
    .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
