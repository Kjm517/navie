/// Runs the generated-diagram jobs for one quiz: plan, draw, retry, flag.
///
/// The Worker does the drawing and the checks one picture per call, so a
/// slow or failed picture costs one item, not the quiz. Each call is retried
/// once with a stricter prompt; a second failure leaves the item flagged —
/// never shown — and the quiz backfills its place from the other kinds.
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ai/ai_gateway_client.dart';
import '../../../core/ai/gemini_service.dart' show QuizSourcePage;
import '../../../core/db/database.dart';
import '../pages/page_background_service.dart';
import 'identification_art.dart';
import 'identification_grading.dart';
import 'quiz_models.dart';

final identificationArtServiceProvider = Provider<IdentificationArtService>(
  (ref) => IdentificationArtService(),
);

/// One picture's outcome, for the self-check.
class GeneratedDiagram {
  const GeneratedDiagram({
    required this.concept,
    required this.questions,
    this.reference,
  });

  final ArtConcept concept;

  /// Every item built from the picture; they share one image.
  final List<QuizQuestion> questions;

  /// The PDF figure it was drawn from, for the side-by-side comparison.
  final ({int pageIndex, QuizHighlight box})? reference;

  IdentificationItem? get item => questions.firstOrNull?.ident;
  bool get flagged => item?.status == IdentificationStatus.flagged;
}

class IdentificationArtService {
  IdentificationArtService({AiGatewayClient? client})
      : _client = client ?? AiGatewayClient();

  final AiGatewayClient _client;

  /// Decoded pictures stay in memory for the session; the R2 copy is the
  /// durable one and is fetched again after a restart.
  static final _bytes = <String, Uint8List>{};

  bool get available => _client.configured;

  /// Picks concepts worth drawing from the selected pages' text.
  Future<List<ArtConcept>> plan({
    required List<QuizSourcePage> pages,
    required int concepts,
    String? documentId,
  }) async {
    if (pages.isEmpty || concepts <= 0) return const [];
    final result = await _client.generate(
      prompt: artPlanPrompt(pages: pages, concepts: concepts),
      maxOutputTokens: 2048,
      operation: 'identification-plan',
      documentId: documentId,
    );
    return parseArtPlan(result.text, pages).take(concepts).toList();
  }

  /// Draws one concept, retrying once with a stricter prompt.
  Future<GeneratedDiagram?> draw({
    required ArtConcept concept,
    required IdentificationMode mode,
    required String sourceText,
    AiGatewayImage? referenceImage,
    ({int pageIndex, QuizHighlight box})? reference,
    String? documentId,
  }) async {
    List<QuizQuestion> last = const [];
    for (final strict in [false, true]) {
      final reply = await _client.identificationArt(
        concept: concept.concept,
        targets: [
          for (final p in concept.parts)
            {'answer': p.answer, 'synonyms': p.synonyms},
        ],
        sourceText: sourceText,
        reference: referenceImage,
        strict: strict,
        documentId: documentId,
      );
      final items = itemsFromArt(
        concept: concept,
        reply: reply,
        mode: mode,
        referenceCrop: reference == null
            ? const [0, 0, 1, 1]
            : [reference.box.x, reference.box.y, reference.box.w, reference.box.h],
      );
      if (items.isNotEmpty) last = items;
      if (items.isNotEmpty &&
          items.first.ident!.status == IdentificationStatus.unverified) {
        break;
      }
      debugPrint(
        'Diagram for "${concept.concept}" failed checks '
        '(${strict ? 'strict retry' : 'first try'}): ${reply['issues']}',
      );
    }
    if (last.isEmpty) return null;
    return GeneratedDiagram(concept: concept, questions: last, reference: reference);
  }

  Future<Uint8List?> imageBytes(String key) async {
    final cached = _bytes[key];
    if (cached != null) return cached;
    final bytes = await _client.fetchFile(key);
    if (bytes != null) _bytes[key] = bytes;
    return bytes;
  }

  /// Cheap AI grading for the rare undecided written answer.
  Future<bool> gradeSemantically(String prompt) async {
    final result = await _client.generate(
      prompt: prompt,
      maxOutputTokens: 64,
      operation: 'identification-grade',
    );
    return parseSemanticGrade(result.text);
  }
}

/// Renders the PDF figure as a reference image under 512 px, as FLUX.2 klein
/// requires. Null when the page cannot be rendered.
Future<AiGatewayImage?> renderFigureReference(
  PageBackgroundService backgrounds,
  NotePage page,
  QuizHighlight box,
) async {
  final full = await backgrounds.loadThumbnail(
    page,
    targetWidth: (500 / box.w.clamp(0.1, 1.0)).clamp(500.0, 1600.0),
  );
  if (full == null) return null;
  try {
    final src = ui.Rect.fromLTWH(
      box.x * full.width,
      box.y * full.height,
      box.w * full.width,
      box.h * full.height,
    );
    final scale = 500 / (src.width > src.height ? src.width : src.height);
    final w = (src.width * scale).clamp(1, 500).round();
    final h = (src.height * scale).clamp(1, 500).round();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      full,
      src,
      ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    final image = await picture.toImage(w, h);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    if (data == null) return null;
    return AiGatewayImage(
      bytes: data.buffer.asUint8List(),
      mimeType: 'image/png',
    );
  } finally {
    full.dispose();
  }
}
