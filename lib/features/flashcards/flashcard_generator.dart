import 'dart:convert';

import '../../core/ai/ai_gateway_client.dart';
import '../../core/ai/formula_style.dart';
import 'flashcards_repository.dart';

/// Turns a document's text into a deck, through the Worker's AI gateway.
///
/// No new Worker route: `/ai/generate` already carries the budget ceiling,
/// the per-user rate limit, the response cache and the usage ledger, and it
/// takes an `operation` label so flashcards show up separately in the admin
/// console. A second endpoint would have had to reimplement all of that to
/// end up in the same place.
///
/// Prompt building and parsing are pure functions so they can be tested
/// without a network: the failure mode that matters here is a model returning
/// *almost* the right shape, and that is reproducible from a fixture.

/// One page of source text.
typedef SourcePage = ({int page, String text});

/// How many cards to ask for, by deck size.
const List<({int count, String label, String hint})> kDeckSizes = [
  (count: 15, label: 'Quick', hint: 'a lecture'),
  (count: 30, label: 'Standard', hint: 'a chapter'),
  (count: 60, label: 'Thorough', hint: 'a unit'),
];

/// Hard ceiling on one generation, independent of what the UI offers.
const int kMaxCardsPerGeneration = 80;

/// Roughly the point where a long chapter stops improving the deck and starts
/// costing tokens. Matches the quiz generator's own budget.
const int kMaxPromptChars = 18000;

/// A line that ends in a page reference: "Staphylococcus ....... 214".
final _trailingPageNumber = RegExp(r'(\.{2,}|\s)\s*\d{1,4}\s*$');

/// Whether a page is a table of contents or an index rather than content.
///
/// These pages are lists of titles, and given one the model writes cards
/// like "What is the title of Chapter 11?" — true to the source and useless
/// to study. They also sit at the front of a textbook, so they used to fill
/// the character budget before any real chapter was reached.
bool looksLikeContentsPage(String text) {
  final lines = text
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.isEmpty) return false;
  final referenced = lines.where(_trailingPageNumber.hasMatch).length;
  // A heading that is the word alone ("Contents", "Index") marks the page.
  // The word inside a subject heading does not: "Index of refraction" and
  // "Gastric contents" are chapters, not listings — unless the page also
  // reads like one.
  final standalone = lines.take(3).any((l) {
    final words = l.toLowerCase().replaceAll(RegExp(r'[^a-z ]'), ' ').trim();
    return RegExp(r'^(table of contents|(brief |detailed )?contents|(subject |general )?index)$')
        .hasMatch(words.replaceAll(RegExp(r'\s+'), ' '));
  });
  if (standalone) return true;
  final heading = lines.take(3).join(' ').toLowerCase();
  if (RegExp(r'\b(table of )?contents\b|^index\b').hasMatch(heading) &&
      referenced >= 3) {
    return true;
  }
  return referenced >= 5 && referenced >= lines.length * 0.5;
}

/// Trims and numbers source pages so the model can cite them back.
///
/// Pages are kept whole and dropped from the end rather than truncated in the
/// middle: half a sentence produces a card whose answer is cut off, which is
/// worse than one fewer page of coverage. Contents and index pages are
/// skipped entirely; see [looksLikeContentsPage].
///
/// When the pages hold more than the budget, evenly spaced pages are kept
/// rather than the first ones. Filling it from the front meant a 40-page
/// chapter produced 30 cards about its first six pages.
List<SourcePage> compactPages(
  List<SourcePage> pages, {
  int maxChars = kMaxPromptChars,
}) {
  final usable = <SourcePage>[
    for (final page in pages)
      if (page.text.trim() case final text
          when text.isNotEmpty && !looksLikeContentsPage(text))
        (page: page.page, text: text),
  ];
  final total = usable.fold<int>(0, (sum, p) => sum + p.text.length);
  if (total <= maxChars) return usable;

  // How many average pages fit, then that many spread across the range.
  final fits = (maxChars * usable.length / total).floor().clamp(
    1,
    usable.length,
  );
  final picks = <int>{
    for (var i = 0; i < fits; i++) (i * usable.length / fits).floor(),
  };

  final kept = <SourcePage>[];
  var budget = maxChars;
  for (final i in picks.toList()..sort()) {
    final page = usable[i];
    // Skip, not stop: one long page should not cost every page after it.
    if (page.text.length > budget) continue;
    kept.add(page);
    budget -= page.text.length;
  }
  return kept;
}

/// Builds the generation prompt.
///
/// [problemSolving] adds formula cards and worked-problem cards, for material
/// that is about calculating something (engineering, physics, accounting)
/// rather than remembering facts. Their backs are longer by design: a
/// formula needs its symbols defined, and a problem its steps.
String buildFlashcardPrompt(
  List<SourcePage> pages, {
  required int count,
  String? additionalInstructions,
  bool problemSolving = false,
}) {
  final buffer = StringBuffer()
    ..writeln(
      'You are making study flashcards from a student\'s own course '
      'material. Write $count cards, or fewer if the source does not hold '
      '$count facts worth studying.',
    )
    ..writeln()
    ..writeln('Rules:')
    ..writeln('- One fact per card. If a card needs "and", split it in two.')
    ..writeln(
      '- The front is a question or a term. Never "What is X?" where X is '
      'the whole answer restated.',
    )
    ..writeln(
      '- The back is the shortest complete answer: a phrase or one '
      'sentence, not a paragraph.',
    )
    ..writeln(
      '- Only use what the source says. Do not add outside knowledge, and '
      'do not invent figures or dates.',
    )
    ..writeln(
      '- Test the subject, never the document. No cards about chapter or '
      'section titles or numbers, which chapter covers what, page numbers, '
      'the table of contents, the authors or the book itself.',
    )
    ..writeln(
      '- Every card must make sense to someone who has never seen this '
      'document. Bad: "What does Chapter 22 cover?" Good: "Which enzyme lets '
      'Staphylococcus aureus clot plasma?"',
    )
    ..writeln(
      '- Skip headings, page furniture, references and anything that is not '
      'a fact worth remembering. Fewer good cards beat $count weak ones.',
    )
    ..writeln('- "page" is the page number the fact came from.')
    ..writeln(
      '- "hint" is optional and may be null. Use it only when the front is '
      'genuinely ambiguous without one.',
    );

  if (problemSolving) {
    buffer
      ..writeln()
      ..writeln('FORMULAS AND PROBLEM SOLVING')
      ..writeln(
        'This deck is for working problems, not only recalling facts. '
        'About half the cards should be of these two kinds, taken only from '
        'formulas, equations and worked examples that are in the source:',
      )
      ..writeln(
        '- Formula card. Front: "Formula for the pitch diameter of a '
        'sprocket?" Back: the formula, then one short line defining each '
        'symbol with its unit, e.g. "D = P / sin(180°/N)\nP = chain pitch '
        '(in), N = number of teeth".',
      )
      ..writeln(
        '- Problem card. Front: a short problem with every given value and '
        'its unit. Never copy a problem from the source with its numbers: keep '
        'the situation and formula, change every given value, and sometimes '
        'ask for an input instead of the result. '
        'Back: the result with its unit on the first line, then the worked '
        'solution, one labelled step per line — "Concept:" (why the formula '
        'applies, one sentence), "Given:", "Formula:", "Step 1:", "Step 2:" '
        '… each showing the substitution and its intermediate value, then '
        '"Check:" with a quick sanity check of units or magnitude.',
      )
      ..writeln(
        '- Solve every problem yourself and check the arithmetic and units '
        'twice. A card with a wrong answer is worse than no card.',
      )
      ..writeln(
        '- These backs may use several lines; the one-sentence rule above '
        'applies to the other cards only.',
      );
  }
  buffer
    ..writeln()
    ..writeln(kFormulaStyleRule);

  final extra = additionalInstructions?.trim();
  if (extra != null && extra.isNotEmpty) {
    buffer
      ..writeln()
      ..writeln(extra);
  }

  buffer
    ..writeln()
    ..writeln(
      'Return JSON only, no prose and no code fence, in exactly this shape:',
    )
    ..writeln('{"cards":[{"front":"...","back":"...","hint":null,"page":1}]}')
    ..writeln()
    ..writeln('SOURCE:');

  for (final page in pages) {
    buffer
      ..writeln('--- page ${page.page} ---')
      ..writeln(page.text);
  }
  return buffer.toString();
}

/// Parses the model's reply into cards.
///
/// Forgiving by design. Models wrap JSON in prose or a code fence often
/// enough that treating it as malformed would fail generations that in fact
/// contain a perfectly good deck. Anything that is not a usable card is
/// dropped rather than throwing, so one bad entry cannot lose the other 29.
List<DraftCard> parseFlashcards(String raw) {
  final json = _extractJsonObject(raw);
  if (json == null) return const [];

  Object? decoded;
  try {
    decoded = jsonDecode(json);
  } catch (_) {
    return const [];
  }

  final list = switch (decoded) {
    {'cards': final List<Object?> cards} => cards,
    final List<Object?> cards => cards,
    _ => const <Object?>[],
  };

  final out = <DraftCard>[];
  final seen = <String>{};
  for (final entry in list) {
    if (entry is! Map) continue;
    final front = _text(entry['front']);
    final back = _text(entry['back']);
    if (front.isEmpty || back.isEmpty) continue;

    // A card whose front equals its back teaches nothing and is a common
    // failure when the source is a glossary.
    if (front.toLowerCase() == back.toLowerCase()) continue;

    if (asksAboutDocument(front)) continue;

    final key = front.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    if (!seen.add(key)) continue;

    final hint = _text(entry['hint']);
    final page = switch (entry['page']) {
      final num n when n > 0 => n.toInt(),
      final String s => int.tryParse(s.trim()),
      _ => null,
    };

    out.add(
      DraftCard(
        front: front,
        back: back,
        hint: hint.isEmpty ? null : hint,
        sourcePage: page,
      ),
    );
    if (out.length >= kMaxCardsPerGeneration) break;
  }
  return out;
}

/// Fronts that quiz the document's layout instead of its subject.
///
/// The prompt forbids these, but the free-tier model does not always listen,
/// so they are dropped here as well. Deliberately narrow: "Section 230",
/// "which part of the cell" or "which section of the nephron" are real
/// subject matter, so only chapter/unit/appendix/page references and
/// "which chapter…"-style questions are caught.
final _documentQuestion = RegExp(
  r'\b(chapter|unit|appendix|module|lesson)\s+[0-9ivxlc]+\b'
  r'|\bpage\s+\d+'
  // "Which unit" and "which module" alone are subject questions ("Which
  // unit is used to measure force?", "Which module provides regular
  // expressions in Python?"); only with document-structure context are they
  // about the layout.
  r'|\bwhich\s+(chapter|lesson|appendix)\b'
  r'|\bwhich\s+(unit|module)\s+(covers|discusses|describes|explains|introduces|deals|of\s+(the|this)\s+(book|course|textbook))\b'
  r'|\bwhich\s+section\s+(covers|discusses|describes|explains)\b'
  r'|\btitle\s+of\s+(the\s+|this\s+)?(chapter|section|unit|book|module|lesson)\b'
  r'|\btable\s+of\s+contents\b'
  r'|\bthis\s+(book|textbook|document)\b',
  caseSensitive: false,
);

/// Whether a card front asks about the document rather than the subject.
bool asksAboutDocument(String front) => _documentQuestion.hasMatch(front);

String _text(Object? value) {
  if (value == null) return '';
  return value.toString().trim();
}

/// Finds the JSON object in a reply that may be fenced or prefaced.
String? _extractJsonObject(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;

  // ```json ... ``` or ``` ... ```
  final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(text);
  final body = fence != null ? fence.group(1)!.trim() : text;

  final start = body.indexOf(RegExp(r'[\[{]'));
  if (start < 0) return null;
  final openChar = body[start];
  final closeChar = openChar == '{' ? '}' : ']';
  final end = body.lastIndexOf(closeChar);
  if (end <= start) return null;
  return body.substring(start, end + 1);
}

/// Asks the gateway for a deck.
///
/// Throws [AiGatewayException] on a gateway failure (including the budget and
/// rate-limit refusals), and [StateError] when the reply contained no usable
/// cards — callers want to tell those apart, because only the second is worth
/// an immediate retry.
Future<List<DraftCard>> generateFlashcards({
  required AiGatewayClient ai,
  required List<SourcePage> pages,
  required int count,
  String? documentId,
  String? additionalInstructions,
  List<AiGatewayImage> images = const [],
  bool problemSolving = false,
}) async {
  final compact = compactPages(pages);
  if (compact.isEmpty && images.isEmpty) {
    final written = pages.map((p) => p.text.trim()).where((t) => t.isNotEmpty);
    final onlyContents =
        written.isNotEmpty && written.every(looksLikeContentsPage);
    throw StateError(
      onlyContents
          ? 'These pages look like a table of contents or an index. Pick '
                'pages with the chapter text itself.'
          : 'No readable text on these pages to make cards from.',
    );
  }

  final wanted = count.clamp(1, kMaxCardsPerGeneration);
  final result = await ai.generate(
    prompt: buildFlashcardPrompt(
      compact,
      count: wanted,
      additionalInstructions: additionalInstructions,
      problemSolving: problemSolving,
    ),
    images: images,
    // ~60 tokens a card plus the JSON scaffolding, with room to spare: a
    // truncated reply is unparseable, and paying for the headroom is much
    // cheaper than paying for the whole generation twice. Worked solutions
    // run to several lines, so problem decks get more.
    maxOutputTokens: (wanted * (problemSolving ? 200 : 90)).clamp(1024, 16000),
    operation: 'flashcards',
    documentId: documentId,
  );

  final cards = parseFlashcards(result.text);
  if (cards.isEmpty) {
    throw StateError(
      'The model did not return usable cards from these pages. Try again, '
      'or pick a section with more written content.',
    );
  }
  return cards.take(wanted).toList();
}
