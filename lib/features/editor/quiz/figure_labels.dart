/// Turns a figure's own printed labels into identification questions.
///
/// A textbook diagram of the body already says "femur", "tibia", "patella",
/// each at a known place on the page — and [PdfTextLine] gives both the words
/// and their boxes. So the question, the answer and the marker can all be read
/// out of the PDF, with no model involved.
///
/// That matters for cost as much as accuracy: asking Gemini for the same items
/// means sending page images (up to [kMaxQuizImagePages] of them), which is
/// the single most expensive thing the quiz does. It also keeps working when
/// the API is rate-limited, which is when a student most wants a quiz.
library;

import 'dart:math' as math;

import '../search/pdf_text_line.dart';
import 'quiz_models.dart';
import 'quiz_quality.dart';

/// One label read off a figure: the word, and where it sits on the page.
class FigureLabel {
  const FigureLabel({required this.text, required this.box});

  final String text;

  /// 0–1 box of the label's own type — the thing to cover up before asking.
  final QuizHighlight box;

  @override
  String toString() => 'FigureLabel($text)';
}

/// Widest a line can be and still be a label rather than a sentence.
const double _maxLabelWidth = 0.32;

/// Fewer than this on a page and there is no figure worth quizzing.
const int _minLabelsPerFigure = 4;

/// Captions describe a figure; they are not parts of it.
final _caption = RegExp(
  r'^\s*(figure|fig\.?|table|plate|chart|graph|exhibit|box)\s*[\d.:()-]',
  caseSensitive: false,
);

/// Page furniture that happens to be short.
final _furniture = RegExp(
  r'^\s*(chapter|section|part|unit|page|copyright|source|adapted|reprinted|'
  r'continued|see also|note|key|legend)\b',
  caseSensitive: false,
);

final _hasLetter = RegExp(r'[A-Za-z]');
final _endsSentence = RegExp(r'[.!?;:,]\s*$');
final _mostlyDigits = RegExp(r'^[\d\s.,:%()+/-]+$');

/// True when [line] reads like a label pointing at part of a diagram.
///
/// Deliberately strict. A false positive becomes a question whose answer is a
/// page number or an axis title, which is worse than one fewer question.
bool isLabelLike(PdfTextLine line) {
  final text = line.text.trim();
  if (text.isEmpty) return false;
  if (text.length < 3 || text.length > 40) return false;
  if (!_hasLetter.hasMatch(text)) return false;
  if (_mostlyDigits.hasMatch(text)) return false;

  // Labels are named, not punctuated: "left ventricle", never "…the heart."
  if (_endsSentence.hasMatch(text)) return false;
  if (_caption.hasMatch(text) || _furniture.hasMatch(text)) return false;

  final words = text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
  if (words < 1 || words > 4) return false;

  // A line spanning the column is prose, whatever its punctuation.
  if (line.w > _maxLabelWidth) return false;
  if (line.w <= 0 || line.h <= 0) return false;

  // "the", "of" — a real answer, not a fragment.
  if (isGenericAnswer(text)) return false;
  if (isLabelFragment(text)) return false;
  return true;
}

const _danglingWords = {
  'and', 'or', 'of', 'the', 'a', 'an', 'to', 'in', 'on', 'with', 'for',
  'by', 'from', 'at', 'into', 'via', '&', '+',
};

/// True when [text] is visibly a piece of a longer label, not a whole one.
///
/// Whatever the joining in [mergeStackedLabelLines] misses — a label split by
/// a leader line, an odd alignment, a reader that broke a run mid-name —
/// must not reach the student as an answer. A whole name opens and closes
/// its brackets and quotes, does not end on a hyphen, and neither starts nor
/// ends on a joining word ("Lining of", "and vein"). Those pieces are dropped;
/// one fewer question is better than one marked against half a name.
bool isLabelFragment(String text) {
  final t = text.trim();
  if (t.isEmpty) return true;
  int count(String ch) => ch.allMatches(t).length;
  if (count('(') != count(')') || count('[') != count(']')) return true;
  if (count('"').isOdd) return true;
  if (RegExp(r'[-–/,&+]$').hasMatch(t) || RegExp(r'^[-–/,&+)\]]').hasMatch(t)) {
    return true;
  }
  final words = t.toLowerCase().split(RegExp(r'\s+'));
  if (words.length > 1 &&
      (_danglingWords.contains(words.first) || _danglingWords.contains(words.last))) {
    return true;
  }
  if (words.length == 1 && _danglingWords.contains(words.single)) return true;
  return false;
}

/// Joins the lines of one label that wraps onto several lines.
///
/// Diagram labels are set in narrow blocks: "Outer / membrane",
/// "Nutrient-binding / protein", "Pore / (porin / proteins)". The text layer
/// reports each line separately, so without this each fragment was asked on
/// its own and the student was marked against half a name.
///
/// Two lines are one label when the second sits directly under the first —
/// a gap under about half a line, or under a full line when the first is
/// visibly unfinished (an open bracket, a trailing hyphen, or a second line
/// starting in lower case or with a bracket) — and they share a left edge,
/// a centre or a right edge, the three ways a label block is aligned. Lines
/// already long enough to be prose are never joined: only labels wrap like
/// this, and joining body text would only produce longer prose.
List<PdfTextLine> mergeStackedLabelLines(List<PdfTextLine> lines) {
  bool short(PdfTextLine l) =>
      l.w <= _maxLabelWidth &&
      l.text.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length <= 4;

  final order = _joinRuns(lines)..sort((a, b) {
      final dy = a.y.compareTo(b.y);
      return dy != 0 ? dy : a.x.compareTo(b.x);
    });
  final used = List<bool>.filled(order.length, false);
  final out = <PdfTextLine>[];
  for (var i = 0; i < order.length; i++) {
    if (used[i]) continue;
    used[i] = true;
    var block = order[i];
    if (!short(block)) {
      out.add(block);
      continue;
    }
    var last = block;
    var parts = 1;
    while (parts < 4) {
      int? next;
      for (var j = i + 1; j < order.length; j++) {
        if (used[j]) continue;
        final cand = order[j];
        final h = math.max(last.h, cand.h);
        final gap = cand.y - (last.y + last.h);
        if (gap > h * 1.05) break;
        if (gap < -h * 0.5 || !short(cand)) continue;
        // Same type size, or it is a different label set smaller or larger.
        if (cand.h > last.h * 1.4 || last.h > cand.h * 1.4) continue;
        final tol = math.max(0.012, h * 0.8);
        final aligned = (cand.x - last.x).abs() <= tol ||
            ((cand.x + cand.w / 2) - (last.x + last.w / 2)).abs() <= tol ||
            ((cand.x + cand.w) - (last.x + last.w)).abs() <= tol;
        if (!aligned) continue;
        final text = block.text.trim();
        final nextText = cand.text.trim();
        // "Cell membrane" / "Inhibitors of:" — a colon opens a note about the
        // label, never a second line of its name.
        if (text.endsWith(':') || nextText.endsWith(':')) continue;
        final unfinished = '('.allMatches(text).length >
                ')'.allMatches(text).length ||
            text.endsWith('-') ||
            RegExp(r'^[a-z(]').hasMatch(nextText);
        if (gap <= h * 0.55 || unfinished) {
          next = j;
          break;
        }
      }
      if (next == null) break;
      used[next] = true;
      final cand = order[next];
      final text = block.text.trim();
      final joined = text.endsWith('-') && RegExp(r'^[a-z]').hasMatch(cand.text.trim())
          ? '${text.substring(0, text.length - 1)}${cand.text.trim()}'
          : '$text ${cand.text.trim()}';
      final left = math.min(block.x, cand.x);
      final top = math.min(block.y, cand.y);
      final right = math.max(block.x + block.w, cand.x + cand.w);
      final bottom = math.max(block.y + block.h, cand.y + cand.h);
      block = PdfTextLine(
        text: joined,
        x: left,
        y: top,
        w: right - left,
        h: bottom - top,
        chars: [...block.chars, ...cand.chars],
      );
      last = cand;
      parts++;
    }
    out.add(block);
  }
  return out;
}

/// Joins pieces of one line that the reader returned as separate runs.
///
/// Some PDFs set "Carrier" and "protein" as two text objects on one
/// baseline; read separately they are two half-names. Pieces on the same
/// baseline, at the same size, closer than a generous word space are one run.
/// Separate labels on one baseline sit much further apart than that.
List<PdfTextLine> _joinRuns(List<PdfTextLine> lines) {
  final order = [...lines]..sort((a, b) {
      final dy = a.y.compareTo(b.y);
      return dy != 0 ? dy : a.x.compareTo(b.x);
    });
  final out = <PdfTextLine>[];
  for (final line in order) {
    final i = out.lastIndexWhere((o) {
      final h = math.max(o.h, line.h);
      // Left and right by x, not by sort order: a run set a hair higher on
      // the same baseline is visited first even when it is the right half.
      final (l, r) = o.x <= line.x ? (o, line) : (line, o);
      final gap = r.x - (l.x + l.w);
      return (o.y - line.y).abs() <= h * 0.3 &&
          (o.h - line.h).abs() <= h * 0.25 &&
          gap >= -h * 0.2 &&
          gap <= h * 0.6;
    });
    if (i < 0) {
      out.add(line);
      continue;
    }
    final o = out[i];
    final (first, second) = o.x <= line.x ? (o, line) : (line, o);
    final left = math.min(o.x, line.x);
    final top = math.min(o.y, line.y);
    final right = math.max(o.x + o.w, line.x + line.w);
    final bottom = math.max(o.y + o.h, line.y + line.h);
    out[i] = PdfTextLine(
      text: '${first.text.trimRight()} ${second.text.trimLeft()}',
      x: left,
      y: top,
      w: right - left,
      h: bottom - top,
      chars: [...first.chars, ...second.chars],
    );
  }
  return out;
}

/// Lines that annotate a label rather than name a part.
///
/// A callout in a pharmacology or pathway figure is a name followed by notes:
/// "Cell membrane / Inhibitors of: / Ergosterol synthesis / Azoles". Only the
/// first is something drawn; the rest describe it, and asking "what is
/// labelled 9?" with the answer "Polyenes" quizzes a drug list, not the
/// picture. Notes are:
///  * a line ending in a colon ("Inhibitors of:", "Disruption of:") and every
///    line stacked directly beneath it;
///  * lines set directly under a label and indented from it ("Direct membrane
///    damage" / "  Polyenes"), which is how a sub-item is typeset.
/// Notes stay visible on the figure; they are just never asked.
Set<PdfTextLine> calloutNotes(List<PdfTextLine> lines) {
  final order = [...lines]..sort((a, b) => a.y.compareTo(b.y));
  final notes = <PdfTextLine>{};

  // Lines directly under [anchor]: small gap, starting within its span.
  Iterable<PdfTextLine> below(PdfTextLine anchor, {required bool indentedOnly}) {
    return order.where((c) {
      if (identical(c, anchor)) return false;
      // One line's height, not the anchor's: a joined two-line name is twice
      // as tall, and measuring indent or gap against that let "Polyenes"
      // pass as a label of its own.
      final h = c.h;
      final tol = math.max(0.006, h * 0.6);
      final gap = c.y - (anchor.y + anchor.h);
      if (gap < -h * 0.3 || gap > h * 1.05) return false;
      if (c.x < anchor.x - tol || c.x > anchor.x + anchor.w) return false;
      return !indentedOnly || c.x > anchor.x + tol;
    });
  }

  void chain(PdfTextLine from) {
    final queue = [from];
    while (queue.isNotEmpty) {
      final anchor = queue.removeLast();
      for (final c in below(anchor, indentedOnly: false)) {
        if (notes.add(c)) queue.add(c);
      }
    }
  }

  for (final line in order) {
    if (line.text.trim().endsWith(':')) {
      notes.add(line);
      chain(line);
    }
  }
  for (final line in order) {
    if (notes.contains(line)) continue;
    for (final sub in below(line, indentedOnly: true)) {
      if (notes.add(sub)) chain(sub);
    }
  }
  return notes;
}

/// Reads the labels off a figure page, or returns empty when there isn't one.
///
/// The test for "is this a figure" is spatial rather than semantic. Body type
/// stacks at a shared left margin; a diagram's labels sit at many different
/// x positions, because they follow the drawing. Counting distinct left edges
/// separates the two without reading a word.
List<FigureLabel> harvestFigureLabels(
  List<PdfTextLine> lines, {
  int maxLabels = 12,
  /// True when a picture has already been located in the page pixels.
  ///
  /// The scatter, stacking and density rules below exist to answer "is there a
  /// figure here?" from text alone. Once the pixels have answered that, they
  /// are not just redundant but wrong: a diagram's labels are being judged by
  /// heuristics designed to reject the slide it sits on.
  bool assumeFigure = false,
  /// The caller already ran [mergeStackedLabelLines] over the whole page —
  /// it has to, before cutting the page down to one picture, or a label
  /// whose second line runs past the picture's edge loses that line.
  bool premerged = false,
}) {
  // "Pore / (porin / proteins)" is one label set over three lines; read line
  // by line it became three questions, one answered "(porin".
  if (!premerged) lines = mergeStackedLabelLines(lines);
  final notes = calloutNotes(lines);
  final candidates = [
    for (final line in lines)
      if (!notes.contains(line) && isLabelLike(line)) line,
  ];
  if (candidates.length < (assumeFigure ? 2 : _minLabelsPerFigure)) {
    return const [];
  }
  if (assumeFigure) return _toLabels(candidates, maxLabels);

  // A vocabulary list or a table of contents is also short lines — but they
  // all begin at the same margin. A figure's do not.
  final buckets = <int>{
    for (final line in candidates) (line.x * 20).floor(),
  };
  if (buckets.length < 3) return const [];

  // Slides and bullet lists are also short lines at several x positions — a
  // title over two columns clears the bucket test above. What separates them
  // from a diagram is stacking: bullets sit in vertical runs at a shared left
  // edge, where a figure's labels follow the artwork and rarely line up more
  // than twice. Without this, a lecture deck produced questions whose answer
  // was a slide subtitle.
  final byBucket = <int, int>{};
  for (final line in candidates) {
    final bucket = (line.x * 20).floor();
    byBucket[bucket] = (byBucket[bucket] ?? 0) + 1;
  }
  final stacked = byBucket.values
      .where((n) => n >= 3)
      .fold<int>(0, (sum, n) => sum + n);
  // A strict majority, not half: a busy diagram can legitimately have a few
  // labels sharing a left edge, and rejecting on a tie threw those away too.
  if (stacked * 2 > candidates.length) return const [];

  // The labels of one figure occupy a region, not the whole sheet: a page of
  // short headings would otherwise qualify.
  var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0;
  for (final line in candidates) {
    minX = math.min(minX, line.x);
    maxX = math.max(maxX, line.x + line.w);
    minY = math.min(minY, line.y);
    maxY = math.max(maxY, line.y + line.h);
  }
  final spread = (maxX - minX) * (maxY - minY);
  if (spread < 0.02) return const [];

  // How much of that region is type. A diagram is mostly drawing with a little
  // lettering; a slide is nearly all lettering. Measured over *every* line on
  // the page, not just the candidates, so body text counts against it.
  var textArea = 0.0;
  for (final line in lines) {
    final overlapW =
        math.min(line.x + line.w, maxX) - math.max(line.x, minX);
    final overlapH =
        math.min(line.y + line.h, maxY) - math.max(line.y, minY);
    if (overlapW > 0 && overlapH > 0) textArea += overlapW * overlapH;
  }
  final regionArea = (maxX - minX) * (maxY - minY);
  if (regionArea > 0 && textArea / regionArea > 0.18) return const [];

  return _toLabels(candidates, maxLabels);
}

List<FigureLabel> _toLabels(List<PdfTextLine> candidates, int maxLabels) {
  final seen = <String>{};
  final out = <FigureLabel>[];
  for (final line in candidates) {
    final text = line.text.trim();
    // The same word labelled twice (a legend and the drawing) is one question.
    if (!seen.add(text.toLowerCase())) continue;
    out.add(
      FigureLabel(
        text: text,
        box: QuizHighlight(
          x: line.x,
          y: line.y,
          w: line.w,
          h: line.h,
          precise: true,
        ),
      ),
    );
    if (out.length >= maxLabels) break;
  }
  return out;
}

/// The part of the page the figure occupies.
///
/// Taken from the labels themselves rather than guessed: they sit on the
/// drawing, so their bounding box plus a margin is the figure. Padding is
/// generous enough to include the artwork the labels point at, and clamped so
/// a label near the edge cannot push the crop off the page.
QuizHighlight figureRegion(List<FigureLabel> labels, {double pad = 0.06}) {
  var left = 1.0, top = 1.0, right = 0.0, bottom = 0.0;
  for (final label in labels) {
    left = math.min(left, label.box.x);
    top = math.min(top, label.box.y);
    right = math.max(right, label.box.x + label.box.w);
    bottom = math.max(bottom, label.box.y + label.box.h);
  }
  if (right <= left || bottom <= top) {
    return const QuizHighlight(x: 0, y: 0, w: 1, h: 1);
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

/// The labels that sit inside [region], with a little tolerance.
///
/// A page can hold two plates. Pairing every label on the page with one
/// picture would blank words that belong to the other and ask about a
/// structure that is not on screen.
List<FigureLabel> labelsInside(
  QuizHighlight region,
  List<FigureLabel> labels, {
  double slack = 0.02,
}) {
  final left = region.x - slack;
  final top = region.y - slack;
  final right = region.x + region.w + slack;
  final bottom = region.y + region.h + slack;
  return [
    for (final label in labels)
      if (label.box.x >= left &&
          label.box.y >= top &&
          label.box.x + label.box.w <= right &&
          label.box.y + label.box.h <= bottom)
        label,
  ];
}

/// Builds identification questions from harvested [labels].
///
/// One question per label, all sharing one figure with every label blanked.
/// Covering only the asked-about word would leave the answer readable on a
/// neighbouring label, or on the same term printed twice.
///
/// These skip the exam-style filter the model's output goes through: that
/// filter exists to catch invented questions, and nothing here is invented —
/// the answer is the word the book printed.
List<QuizQuestion> identificationFromLabels(
  int pageIndex,
  List<FigureLabel> labels, {
  int max = 8,
  /// The picture the labels belong to, when it has been located in the page
  /// pixels. Without it the crop falls back to the labels' own bounding box,
  /// which on a plate whose labels run down one side shows the column of
  /// words instead of the drawing they point at.
  QuizHighlight? region,
}) {
  if (labels.isEmpty) return const [];
  final crop = region ?? figureRegion(labels);
  final erase = [for (final label in labels) label.box];

  final out = <QuizQuestion>[];
  for (var i = 0; i < labels.length && out.length < max; i++) {
    final label = labels[i];
    out.add(
      QuizQuestion(
        kind: QuizKind.identification,
        // The marker number is what the student is looking at, so the prompt
        // names it rather than saying "the marked part".
        prompt: 'What is labelled ${i + 1} on this figure?',
        choices: const [],
        correctIndex: 0,
        acceptedAnswer: label.text,
        explanation:
            'The figure on page ${pageIndex + 1} labels this part '
            '"${label.text}". Reading it against the parts around it is what '
            'makes the diagram usable rather than memorised.',
        pageIndex: pageIndex,
        highlight: label.box,
        figure: QuizFigure(region: crop, erase: erase, targetIndex: i),
      ),
    );
  }
  return out;
}

/// [region] grown to take in [boxes], with a little margin, on the page.
QuizHighlight _cropAround(
  QuizHighlight region,
  List<QuizHighlight> boxes, {
  double pad = 0.012,
}) {
  var left = region.x, top = region.y;
  var right = region.x + region.w, bottom = region.y + region.h;
  for (final b in boxes) {
    left = math.min(left, b.x - pad);
    top = math.min(top, b.y - pad);
    right = math.max(right, b.x + b.w + pad);
    bottom = math.max(bottom, b.y + b.h + pad);
  }
  left = left.clamp(0.0, 1.0);
  top = top.clamp(0.0, 1.0);
  right = right.clamp(0.0, 1.0);
  bottom = bottom.clamp(0.0, 1.0);
  return QuizHighlight(
    x: left,
    y: top,
    w: right - left,
    h: bottom - top,
    precise: true,
  );
}

/// Maps a page-space box into the figure crop's own 0–1 space.
IdRect _intoCrop(QuizHighlight crop, QuizHighlight box, {double pad = 0.004}) {
  final x = ((box.x - pad - crop.x) / crop.w).clamp(0.0, 1.0).toDouble();
  final y = ((box.y - pad - crop.y) / crop.h).clamp(0.0, 1.0).toDouble();
  final r = ((box.x + box.w + pad - crop.x) / crop.w).clamp(0.0, 1.0).toDouble();
  final b = ((box.y + box.h + pad - crop.y) / crop.h).clamp(0.0, 1.0).toDouble();
  return IdRect(x: x, y: y, w: (r - x).clamp(0.001, 1.0), h: (b - y).clamp(0.001, 1.0));
}

/// Identification items in the chosen answer [mode], from a figure's labels.
///
/// Every label is covered, whatever the mode, so no neighbour gives an answer
/// away. What differs is what is asked:
///  * [IdentificationMode.written] — one item per label, one marked blank;
///  * [IdentificationMode.markers] — one item per figure (up to
///    [kMaxMarkersPerItem] blanks), one input per number;
///  * [IdentificationMode.hotspot] — up to [kMaxHotspotsPerItem] terms per
///    item, and the student taps the blank that labels each.
///
/// On a PDF figure the label box is where the book put the word, not the
/// structure the leader line points at — so a hotspot here asks "which blank
/// is the femur's", which the drawing does answer unambiguously, and never
/// "tap the femur", which would need a model to guess where it is.
///
/// Regions are stored in the crop's own space: the item never refers to page
/// coordinates once built, so the same model serves a generated picture.
List<QuizQuestion> identificationItemsFromLabels(
  int pageIndex,
  List<FigureLabel> labels, {
  required IdentificationMode mode,
  required QuizHighlight region,
  int max = 8,
}) {
  if (labels.length < 2) return const [];
  // The picture plus every label that belongs to it. A label set just above
  // or beside the detected artwork was blanked half off the edge of the crop,
  // with its number cut in two.
  final crop = _cropAround(region, [for (final l in labels) l.box]);
  // Two labels whose blanks overlap would make a marker mean either word.
  final kept = <FigureLabel>[];
  final targets = <IdentificationTarget>[];
  for (final label in labels) {
    final rect = _intoCrop(crop, label.box);
    final candidate = IdentificationTarget(
      id: 'p$pageIndex-${targets.length}',
      answer: label.text,
      region: rect,
      marker: targets.length + 1,
    );
    final clash = targets.any(
      (t) =>
          regionOverlap(t.region, rect) > 0.35 ||
          t.answer.toLowerCase() == label.text.toLowerCase(),
    );
    if (clash) continue;
    kept.add(label);
    targets.add(candidate);
  }
  if (targets.length < 2) return const [];

  // Covers are the printed labels, every copy of each: a figure that prints
  // "Femur" twice asks it once (the targets above are de-duplicated), but
  // the second copy must not stay readable during the question.
  final image = IdentificationImage(
    kind: IdentificationImageKind.pdfFigure,
    pageIndex: pageIndex,
    crop: [crop.x, crop.y, crop.w, crop.h],
    covers: [for (final l in labels) _intoCrop(crop, l.box)],
  );
  // Older clients number erase boxes 1, 2, 3… in list order, so the kept
  // labels come first, in target order: box n is then marker n, as the
  // prompt says. Labels dropped for overlapping still get covered, after
  // them, with numbers no question uses.
  final legacyFigure = QuizFigure(
    region: crop,
    erase: [
      for (final l in kept) l.box,
      for (final l in labels)
        if (!kept.contains(l)) l.box,
    ],
    targetIndex: 0,
  );

  QuizQuestion build(List<IdentificationTarget> asked, String prompt, {int? legacyIndex}) {
    final answer = asked.length == 1
        ? asked.single.answer
        : asked.map((t) => t.answer).join(' · ');
    return QuizQuestion(
      kind: QuizKind.identification,
      prompt: prompt,
      choices: const [],
      correctIndex: 0,
      acceptedAnswer: answer,
      explanation:
          'The figure on page ${pageIndex + 1} labels '
          '${asked.length == 1 ? 'this part "${asked.single.answer}"' : 'these parts ${asked.map((t) => '"${t.answer}"').join(', ')}'}. '
          'Reading each against the parts around it is what makes the diagram '
          'usable rather than memorised.',
      pageIndex: pageIndex,
      highlight: legacyIndex == null ? null : kept[legacyIndex].box,
      // The exact label boxes. Without this the page preview searched for
      // the answer's words and lit up every label sharing one ("protein").
      location: QuizAnswerLocation(
        pageIndex: pageIndex,
        marks: [
          for (final t in asked) kept[targets.indexOf(t)].box,
        ],
        exact: true,
      ),
      // Older app versions reading synced history still get a blanked figure.
      figure: legacyIndex == null
          ? null
          : QuizFigure(
              region: legacyFigure.region,
              erase: legacyFigure.erase,
              targetIndex: legacyIndex,
            ),
      ident: IdentificationItem(
        mode: mode,
        image: image,
        targets: targets,
        asked: [for (final t in asked) t.id],
      ),
    );
  }

  final out = <QuizQuestion>[];
  switch (mode) {
    case IdentificationMode.written:
      for (var i = 0; i < targets.length && out.length < max; i++) {
        out.add(build(
          [targets[i]],
          'What is labelled ${targets[i].marker} on this figure?',
          legacyIndex: i,
        ));
      }
    case IdentificationMode.markers:
      for (var i = 0; i < targets.length && out.length < max; i += kMaxMarkersPerItem) {
        final group = targets.skip(i).take(kMaxMarkersPerItem).toList();
        if (group.length < 2 && out.isNotEmpty) break;
        out.add(build(group, 'Name each numbered part of this figure.'));
      }
    case IdentificationMode.hotspot:
      for (var i = 0; i < targets.length && out.length < max; i += kMaxHotspotsPerItem) {
        final group = targets.skip(i).take(kMaxHotspotsPerItem).toList();
        final names = group.map((t) => t.answer).join(', ');
        out.add(build(
          group,
          group.length == 1
              ? 'Tap the blank that labels the $names.'
              : 'Tap the blank that labels each part, in turn: $names.',
        ));
      }
  }
  return out;
}

/// Prose inside a located "figure" means it is a text panel, not a picture.
///
/// A diagram's own lettering is a handful of short names. Three or more
/// sentence-length lines inside the box — a summary panel's bullets, a case
/// study, a slide's body — and the box is layout, whatever its pixels say.
bool looksLikeTextPanel(List<PdfTextLine> inside) {
  if (inside.isEmpty) return false;
  final long = inside.where((l) {
    final words = l.text.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    return words.length >= 6;
  }).length;
  return long >= 3 || (inside.length >= 4 && long * 3 >= inside.length);
}

/// The caption printed with the figure at [region], joined across its lines.
///
/// Captions start "FIGURE 20-1" (or "Fig. 3") just below the picture, or just
/// above it, and wrap at the column. Null when the figure has none.
String? figureCaption(QuizHighlight region, List<PdfTextLine> lines) {
  final bottom = region.y + region.h;
  PdfTextLine? start;
  var best = double.infinity;
  for (final line in lines) {
    if (!_caption.hasMatch(line.text)) continue;
    final overlapsX = line.x < region.x + region.w + 0.05 &&
        line.x + line.w > region.x - 0.05;
    if (!overlapsX) continue;
    final below = line.y - bottom;
    final above = region.y - (line.y + line.h);
    final gap = below >= -0.01 && below <= 0.08
        ? below.abs()
        : above >= -0.01 && above <= 0.05
        ? above.abs() + 0.01
        : double.infinity;
    if (gap < best) {
      best = gap;
      start = line;
    }
  }
  if (start == null) return null;
  final sorted = [...lines]..sort((a, b) => a.y.compareTo(b.y));
  final parts = <String>[start.text.trim()];
  var last = start;
  for (final line in sorted) {
    if (line.y <= last.y || parts.length >= 6) continue;
    if ((line.x - start.x).abs() > 0.04) continue;
    if (line.y - (last.y + last.h) > last.h * 1.2) break;
    if (_caption.hasMatch(line.text)) break;
    parts.add(line.text.trim());
    last = line;
  }
  return parts
      .join(' ')
      .replaceAll(RegExp(r'-\s+(?=[a-z])'), '')
      .replaceAll(RegExp(r'\s+'), ' ');
}

/// What a caption says the figure's own arrows point at.
///
/// "The clear areas in the gram-positive rods are unstained spores (arrows)."
/// gives "unstained spores". Unlabelled micrographs are common in medical and
/// biology texts, and their arrows are as much a question as a label is —
/// with the answer printed in the caption rather than on the picture, so
/// nothing on the cropped image gives it away.
({String subject, String answer, List<String> synonyms, String pointer})?
    arrowTarget(String caption) {
  final matches = RegExp(
    r'([A-Za-z][A-Za-z\s\-]{1,80}?)\s*\((white |black |red |small |large )?(arrows?|arrowheads?)\)',
    caseSensitive: false,
  ).allMatches(caption).toList();
  if (matches.isEmpty) return null;
  final m = matches.first;
  String pointerOf(RegExpMatch x) {
    final kind = x.group(3)!.toLowerCase();
    final plural = kind.endsWith('s') ? kind : '${kind}s';
    final colour = x.group(2)?.trim().toLowerCase();
    return colour == null || colour.isEmpty ? plural : '$colour $plural';
  }

  // "nuclei (black arrows) and fibres (white arrows)": two groups. The
  // question must say which arrows it means, and when the caption gives no
  // way to tell them apart it cannot be asked fairly at all.
  var pointer = 'arrows';
  if (matches.length > 1) {
    final pointers = matches.map(pointerOf).toList();
    if (pointers.toSet().length != pointers.length) return null;
    pointer = pointers.first;
  }
  var phrase = m.group(1)!.trim();
  // Only the clause the arrow belongs to: "... rods are unstained spores".
  final clause = RegExp(
    r'.*\b(?:are|is|shows?|showing|indicates?|indicating|with|of|contains?|note)\s+',
    caseSensitive: false,
  );
  phrase = phrase.replaceFirst(clause, '');
  final words = phrase
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .toList();
  while (words.isNotEmpty &&
      {'the', 'a', 'an', 'these', 'this', 'its', 'their'}
          .contains(words.first.toLowerCase())) {
    words.removeAt(0);
  }
  if (words.isEmpty || words.length > 4) return null;
  final answer = words.join(' ');
  if (isGenericAnswer(answer) || answer.length < 3) return null;
  final head = words.last;
  const vague = {
    'cells', 'cell', 'structures', 'structure', 'areas', 'area', 'parts',
    'part', 'bodies', 'body', 'organisms', 'organism', 'forms', 'form',
  };
  final synonyms = [
    if (words.length > 1 && head.length >= 5 && !vague.contains(head.toLowerCase()))
      head,
  ];
  // "FIGURE 20-1 Bacillus cereus." — the figure's subject, for the prompt.
  final afterNumber = caption.replaceFirst(
    RegExp(r'^\s*(figure|fig\.?)\s*[\d.\-–]+\s*', caseSensitive: false),
    '',
  );
  final firstSentence = afterNumber.split(RegExp(r'(?<=[.:])\s')).first;
  final subjectWords = firstSentence.replaceAll(RegExp(r'[.:]$'), '').trim();
  final subject = subjectWords.split(' ').length <= 6 &&
          !subjectWords.toLowerCase().contains(answer.toLowerCase())
      ? subjectWords
      : '';
  return (subject: subject, answer: answer, synonyms: synonyms, pointer: pointer);
}

/// A written question about what an unlabelled figure's arrows point at.
///
/// The arrows are the book's own, so nothing is painted on the picture: the
/// target is the whole image, unnumbered (marker 0), and it is asked the same
/// way whatever answer mode the quiz uses — there is one part to name.
QuizQuestion? arrowQuestion(
  int pageIndex,
  QuizHighlight region,
  String caption,
) {
  final target = arrowTarget(caption);
  if (target == null) return null;
  final t = IdentificationTarget(
    id: 'p$pageIndex-arrows',
    answer: target.answer,
    synonyms: target.synonyms,
    region: const IdRect(x: 0, y: 0, w: 1, h: 1),
    marker: 0,
  );
  return QuizQuestion(
    kind: QuizKind.identification,
    prompt: target.subject.isEmpty
        ? 'What do the ${target.pointer} in this figure point to?'
        : 'This figure shows ${target.subject}. What do the ${target.pointer} point to?',
    choices: const [],
    correctIndex: 0,
    acceptedAnswer: target.answer,
    explanation: 'From the caption on page ${pageIndex + 1}: "$caption"',
    pageIndex: pageIndex,
    ident: IdentificationItem(
      mode: IdentificationMode.written,
      image: IdentificationImage(
        kind: IdentificationImageKind.pdfFigure,
        pageIndex: pageIndex,
        crop: [region.x, region.y, region.w, region.h],
      ),
      targets: [t],
      asked: [t.id],
    ),
  );
}
