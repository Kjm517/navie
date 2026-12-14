/// Filling an identification gap with a generated illustration.
///
/// Only reached when the selected pages do not hold enough labelled figures
/// for the identification share of the quiz. The PDF's own figures stay the
/// primary source: they are the book's drawing, free, and right.
///
/// The pipeline, and which side runs each step:
///  1. pick concepts that suit visual identification from the selected text
///     (a text model; [artPlanPrompt] / [parseArtPlan]) — every part must be
///     named in the page text, or it is dropped here;
///  2. draw a label-free illustration, the PDF figure as reference (Worker);
///  3. analyse the *generated* image and locate each part as a 0–1 box
///     (Worker, Moondream) — PDF coordinates are never reused;
///  4. validate: parts found once each, no overlap, no writing (Worker);
///  5. on failure retry once with a stricter prompt, then flag
///     ([IdentificationArtService] in identification_art_service.dart);
///  6. nothing reaches the quiz until the student accepts it in the
///     self-check, with the original figure beside it for comparison.
///
/// Everything in this file is pure so the parsing and item-building — where a
/// model returning *almost* the right shape does its damage — is tested from
/// fixtures.
library;

import 'dart:convert';

import '../../../core/ai/gemini_service.dart' show QuizSourcePage;
import 'identification_grading.dart';
import 'quiz_models.dart';

/// One picture to draw: what it shows and which parts to ask about.
class ArtConcept {
  const ArtConcept({
    required this.concept,
    required this.pageIndex,
    required this.parts,
  });

  final String concept;
  final int pageIndex;
  final List<({String answer, List<String> synonyms})> parts;
}

/// Most pictures generated for one quiz. The Worker also caps per user per
/// day; this keeps one quiz from spending the whole day's share.
const int kMaxArtPerQuiz = 4;

/// How many questions one picture yields in [mode].
int questionsPerArt(IdentificationMode mode, int parts) => switch (mode) {
      IdentificationMode.markers => 1,
      IdentificationMode.written => parts,
      IdentificationMode.hotspot => (parts / kMaxHotspotsPerItem).ceil(),
    };

/// Pictures needed for [need] questions, assuming about four parts each.
int artNeeded(IdentificationMode mode, int need) {
  if (need <= 0) return 0;
  final per = questionsPerArt(mode, 4);
  return ((need + per - 1) ~/ per).clamp(1, kMaxArtPerQuiz);
}

/// The most page text the Worker reads when checking that a part is named
/// (`MAX_SOURCE_CHARS` in worker/src/ai/identification-art.ts).
const int kArtSourceChars = 4000;

/// Ceiling on the source block of [artPlanPrompt]. The gateway refuses
/// prompts over 200,000 characters before inference; this leaves room for
/// the instructions and keeps planning one ordinary-sized request.
const int kArtPlanSourceChars = 120000;

/// One bounded excerpt per page, in page order: the text the planner reads
/// *and* the text the draw request sends for that page.
///
/// Planning from the same excerpt the Worker will check is what keeps a part
/// the planner accepted from failing the Worker's grounding check because it
/// was named only past the cut-off.
List<QuizSourcePage> artSourceExcerpts(List<QuizSourcePage> pages) {
  final byPage = <int, StringBuffer>{};
  for (final p in pages) {
    final buf = byPage.putIfAbsent(p.pageIndex, StringBuffer.new);
    if (buf.isNotEmpty) buf.write('\n');
    buf.write(p.text);
  }
  final out = <QuizSourcePage>[];
  var total = 0;
  for (final index in byPage.keys.toList()..sort()) {
    var text = byPage[index]!.toString();
    if (text.length > kArtSourceChars) text = text.substring(0, kArtSourceChars);
    if (total + text.length > kArtPlanSourceChars) break;
    total += text.length;
    out.add(QuizSourcePage(pageIndex: index, text: text));
  }
  return out;
}

String artPlanPrompt({
  required List<QuizSourcePage> pages,
  required int concepts,
}) {
  final source = pages
      .map((p) => '[page index ${p.pageIndex}]\n${p.text}')
      .join('\n\n');
  return '''
You choose diagrams for an identification quiz ("name the marked part").
From the source below, pick $concepts concept${concepts == 1 ? '' : 's'} that suit a labelled diagram: a structure with 3 to 6 distinct, visible parts (an organ, a cell, a microorganism, an apparatus). Skip processes, timelines, tables and anything not drawable.

Rules:
- Every part name must appear in the source text, spelled as the source spells it.
- Parts must be visibly separate in a drawing and not contain one another.
- "concept" is a short noun phrase for what to draw, e.g. "a eukaryotic animal cell". Do not name the parts in it.
- "synonyms" are other names the source or standard textbooks use for the same part, or [].

Return JSON only:
[{"concept":"...","pageIndex":0,"parts":[{"answer":"...","synonyms":[]}]}]

SOURCE
$source''';
}

/// Synonyms sent per part; the Worker ignores any past this
/// (`MAX_SYNONYMS` in worker/src/ai/identification-art.ts).
const int kMaxArtSynonyms = 6;

/// Parses the plan, keeping only parts the page text actually names.
///
/// A part the model added from general knowledge is exactly the hallucination
/// the spec forbids: the quiz would grade the student against something their
/// own document never said.
List<ArtConcept> parseArtPlan(String text, List<QuizSourcePage> pages) {
  final start = text.indexOf('[');
  final end = text.lastIndexOf(']');
  if (start < 0 || end <= start) return const [];
  Object? decoded;
  try {
    decoded = jsonDecode(text.substring(start, end + 1));
  } catch (_) {
    return const [];
  }
  if (decoded is! List) return const [];
  if (pages.isEmpty) return const [];
  final pageText = {for (final p in pages) p.pageIndex: p.text};
  final out = <ArtConcept>[];
  for (final raw in decoded) {
    if (raw is! Map) continue;
    final concept = (raw['concept'] ?? '').toString().trim();
    final pageRaw = raw['pageIndex'];
    // A malformed entry is skipped, not allowed to throw away the plan.
    final int page;
    if (pageRaw == null) {
      page = -1;
    } else if (pageRaw is num) {
      // 1e999 decodes to infinity, and toInt() throws on it.
      if (!pageRaw.isFinite) continue;
      page = pageRaw.toInt();
    } else if (pageRaw is String && int.tryParse(pageRaw.trim()) != null) {
      page = int.parse(pageRaw.trim());
    } else {
      continue;
    }
    final partsRaw = raw['parts'];
    if (concept.isEmpty || partsRaw is! List) continue;
    final candidates = <({String answer, List<String> synonyms})>[];
    for (final p in partsRaw) {
      if (p is! Map) continue;
      final answer = (p['answer'] ?? '').toString().trim();
      if (answer.isEmpty || answer.length > 60) continue;
      final synRaw = p['synonyms'];
      final synonyms = [
        if (synRaw is List)
          for (final s in synRaw)
            if (s is String && s.trim().isNotEmpty && s.length <= 60) s.trim(),
      ];
      candidates.add((answer: answer, synonyms: synonyms));
    }
    // Grounded against one page's excerpt — the one the draw will send. When
    // the model's page index names no selected page, the page that grounds
    // the most parts is used, so grounding and drawing still agree.
    //
    // The Worker reads only the first [kMaxArtSynonyms] synonyms, so the ones
    // this page names go first: a part grounded here by its seventh synonym
    // would otherwise be refused there.
    List<({String answer, List<String> synonyms})> grounded(String text) {
      // Normalised once per page, not once per term.
      final source = ' ${normalizeAnswer(text)} ';
      bool named(String term) {
        final needle = normalizeAnswer(term);
        return needle.isNotEmpty && source.contains(' $needle ');
      }

      final seen = <String>{};
      final kept = <({String answer, List<String> synonyms})>[];
      for (final c in candidates) {
        final onPage = [for (final s in c.synonyms) if (named(s)) s];
        if (!named(c.answer) && onPage.isEmpty) continue;
        if (!seen.add(normalizeAnswer(c.answer))) continue;
        kept.add((
          answer: c.answer,
          synonyms: [
            ...onPage,
            for (final s in c.synonyms) if (!onPage.contains(s)) s,
          ].take(kMaxArtSynonyms).toList(),
        ));
        if (kept.length >= kMaxMarkersPerItem) break;
      }
      return kept;
    }

    var pageIndex = page;
    var parts = const <({String answer, List<String> synonyms})>[];
    if (pageText.containsKey(page)) {
      parts = grounded(pageText[page]!);
    } else {
      for (final p in pages) {
        final g = grounded(p.text);
        if (g.length > parts.length) {
          parts = g;
          pageIndex = p.pageIndex;
        }
      }
    }
    if (parts.length < 2) continue;
    // The concept must not give the parts away: "a cell showing the nucleus".
    final conceptWords = normalizeAnswer(concept).split(' ').toSet();
    final leaks = parts.any((p) {
      final words = normalizeAnswer(p.answer).split(' ');
      return words.every(conceptWords.contains);
    });
    if (leaks) continue;
    out.add(ArtConcept(concept: concept, pageIndex: pageIndex, parts: parts));
  }
  return out;
}

/// Whole-word, plural-tolerant: "does the source say this term".
bool termInSource(String term, String source) {
  final needle = normalizeAnswer(term);
  if (needle.isEmpty) return false;
  return ' ${normalizeAnswer(source)} '.contains(' $needle ');
}

/// Builds the quiz items for one generated picture from the Worker's reply.
///
/// The parts' regions come from the Worker's analysis of the generated image,
/// in that image's own 0–1 space. A reply that failed validation becomes
/// [IdentificationStatus.flagged] with its reasons; one that passed is
/// [IdentificationStatus.unverified] — still not publishable until the
/// student accepts it.
List<QuizQuestion> itemsFromArt({
  required ArtConcept concept,
  required Map<String, dynamic> reply,
  required IdentificationMode mode,
  List<double> referenceCrop = const [0, 0, 1, 1],
}) {
  final key = reply['key'];
  if (key is! String || key.isEmpty) return const [];
  final width = (reply['width'] as num?)?.toDouble() ?? 1;
  final height = (reply['height'] as num?)?.toDouble() ?? 1;
  final issues = [
    if (reply['issues'] is List)
      for (final i in reply['issues'] as List)
        if (i is String) i,
  ];
  final ok = reply['ok'] == true && issues.isEmpty;

  final synonymsFor = {
    for (final p in concept.parts) normalizeAnswer(p.answer): p.synonyms,
  };
  final targets = <IdentificationTarget>[];
  final located = reply['targets'];
  if (located is List) {
    for (final raw in located) {
      if (raw is! Map) continue;
      final answer = raw['answer'];
      final box = raw['box'];
      if (answer is! String || box is! Map) continue;
      final region = IdRegion.tryParse({...box, 'shape': 'rect'});
      if (region == null) continue;
      targets.add(IdentificationTarget(
        id: 'g${key.hashCode.toUnsigned(20)}-${targets.length}',
        answer: answer,
        synonyms: synonymsFor[normalizeAnswer(answer)] ?? const [],
        region: region,
        marker: targets.length + 1,
      ));
    }
  }
  final aspect = height > 0 ? width / height : 1.0;
  final local = identificationIssues(targets, aspect: aspect);
  final allIssues = [...issues, ...local];
  final status = ok && local.isEmpty && targets.length >= 2
      ? IdentificationStatus.unverified
      : IdentificationStatus.flagged;
  if (targets.isEmpty) return const [];

  final image = IdentificationImage(
    kind: IdentificationImageKind.generated,
    pageIndex: concept.pageIndex,
    crop: referenceCrop,
    assetKey: key,
    aspect: aspect,
  );

  QuizQuestion build(List<IdentificationTarget> asked, String prompt) {
    return QuizQuestion(
      kind: QuizKind.identification,
      prompt: prompt,
      choices: const [],
      correctIndex: 0,
      acceptedAnswer: asked.length == 1
          ? asked.single.answer
          : asked.map((t) => t.answer).join(' · '),
      explanation:
          'This diagram of ${concept.concept} was drawn from page '
          '${concept.pageIndex + 1}, which names '
          '${asked.map((t) => '"${t.answer}"').join(', ')}. '
          'See page ${concept.pageIndex + 1}.',
      pageIndex: concept.pageIndex,
      ident: IdentificationItem(
        mode: mode,
        image: image,
        targets: targets,
        asked: [for (final t in asked) t.id],
        status: status,
        issues: allIssues,
      ),
    );
  }

  return switch (mode) {
    IdentificationMode.markers => [
        build(targets, 'Name each numbered part of this diagram.'),
      ],
    IdentificationMode.written => [
        for (final t in targets)
          build([t], 'What is the part marked ${t.marker} on this diagram?'),
      ],
    IdentificationMode.hotspot => [
        for (var i = 0; i < targets.length; i += kMaxHotspotsPerItem)
          () {
            final group = targets.skip(i).take(kMaxHotspotsPerItem).toList();
            final names = group.map((t) => t.answer).join(', ');
            return build(
              group,
              group.length == 1
                  ? 'Tap the $names on this diagram.'
                  : 'Tap each part on this diagram, in turn: $names.',
            );
          }(),
      ],
  };
}

/// Marks every item built from one picture as reviewed.
List<QuizQuestion> withReview(List<QuizQuestion> items, {required bool accepted}) => [
      for (final q in items)
        if (q.ident != null)
          q.copyWith(
            ident: q.ident!.copyWith(
              status: accepted && q.ident!.status == IdentificationStatus.unverified
                  ? IdentificationStatus.verified
                  : IdentificationStatus.flagged,
              issues: accepted
                  ? q.ident!.issues
                  : [...q.ident!.issues, 'Rejected in the self-check.'],
            ),
          )
        else
          q,
    ];
