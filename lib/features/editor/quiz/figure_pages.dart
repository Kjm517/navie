/// Which pages of a long document are worth looking at for figures.
///
/// A quiz cannot read a 900-page textbook, so it samples. An even spread is
/// the right sample for prose — it ranges over the whole book — and the wrong
/// one for figures, which sit on particular pages. Every eighth page of an
/// anatomy atlas is mostly text, so "All pages" reported no diagrams while a
/// hand-picked range of the same book was full of them.
///
/// The fix is to let the pages that already look like figure pages into the
/// sample first. The evidence is free: page text is stored as it is indexed,
/// and a plate announces itself with a caption.
library;

import 'quiz_models.dart';

/// `Fig. 23.` / `Figure 7-2` — a caption, in the forms textbooks print.
final _caption = RegExp(
  r'(^|\n|\s)(fig\.?|figure|plate)\s*\.?\s*\d',
  caseSensitive: false,
);

/// `1 — cytolemma; 2 — ...` — the key under a numbered plate.
final _legendEntry = RegExp(r'\d{1,2}\s*[—–−-]\s*[A-Za-z]');

/// True when [text] reads like the page carries an illustration.
///
/// Deliberately cheap and deliberately loose: this only decides what to look
/// at, and the pixel scan still has to agree there is a picture there. A
/// false positive costs one page render; a false negative costs the figure.
bool looksLikeFigurePage(String? text) {
  if (text == null) return false;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return false;
  if (_caption.hasMatch(trimmed)) return true;
  // Two key entries, not one: a single "5 — 7" is a page range in a footnote.
  return _legendEntry.allMatches(trimmed).length >= 2;
}

/// Picks the pages a quiz will read.
///
/// [figurePages] are the ones whose stored text announces an illustration.
/// They go in first when the quiz wants identification, but never take the
/// whole budget: a quiz is usually mixed, and filling it with plates would
/// starve the written questions of the rest of the book.
Set<int> chooseQuizPages({
  required Set<int> all,
  required int cap,
  Set<int> figurePages = const {},
  bool wantsIdentification = false,
  bool identificationOnly = false,
}) {
  if (cap <= 0) return {};
  if (all.length <= cap) return all;
  if (!wantsIdentification || figurePages.isEmpty) {
    return samplePageIndices(all, cap);
  }

  final eligible = figurePages.where(all.contains).toList()..sort();
  final share = identificationOnly ? cap : (cap * 0.6).round();
  final chosen = <int>{
    ...samplePageIndices(eligible.toSet(), share.clamp(1, cap)),
  };
  // The rest keeps ranging over the document, so the written questions are
  // not all drawn from whichever chapter happens to be illustrated.
  if (chosen.length < cap) {
    for (final page in samplePageIndices(all, cap)) {
      if (chosen.length >= cap) break;
      chosen.add(page);
    }
  }
  return chosen;
}
