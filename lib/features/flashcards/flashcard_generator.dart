import 'dart:convert';

import '../../core/ai/ai_gateway_client.dart';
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

/// Trims and numbers source pages so the model can cite them back.
///
/// Pages are kept whole and dropped from the end rather than truncated in the
/// middle: half a sentence produces a card whose answer is cut off, which is
/// worse than one fewer page of coverage.
List<SourcePage> compactPages(
  List<SourcePage> pages, {
  int maxChars = kMaxPromptChars,
}) {
  final kept = <SourcePage>[];
  var budget = maxChars;
  for (final page in pages) {
    final text = page.text.trim();
    if (text.isEmpty) continue;
    if (text.length > budget) break;
    kept.add((page: page.page, text: text));
    budget -= text.length;
  }
  return kept;
}

/// Builds the generation prompt.
String buildFlashcardPrompt(
  List<SourcePage> pages, {
  required int count,
  String? additionalInstructions,
}) {
  final buffer = StringBuffer()
    ..writeln(
      'You are making study flashcards from a student\'s own course '
      'material. Write exactly $count cards.',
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
      '- Skip headings, page furniture, references and anything that is not '
      'a fact worth remembering.',
    )
    ..writeln('- "page" is the page number the fact came from.')
    ..writeln(
      '- "hint" is optional and may be null. Use it only when the front is '
      'genuinely ambiguous without one.',
    );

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
    ..writeln(
      '{"cards":[{"front":"...","back":"...","hint":null,"page":1}]}',
    )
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
}) async {
  final compact = compactPages(pages);
  if (compact.isEmpty && images.isEmpty) {
    throw StateError('No readable text on these pages to make cards from.');
  }

  final wanted = count.clamp(1, kMaxCardsPerGeneration);
  final result = await ai.generate(
    prompt: buildFlashcardPrompt(
      compact,
      count: wanted,
      additionalInstructions: additionalInstructions,
    ),
    images: images,
    // ~60 tokens a card plus the JSON scaffolding, with room to spare: a
    // truncated reply is unparseable, and paying for the headroom is much
    // cheaper than paying for the whole generation twice.
    maxOutputTokens: (wanted * 90).clamp(1024, 16000),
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
