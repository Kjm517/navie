import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../features/editor/quiz/quiz_models.dart';
import 'ai_gateway_client.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:http/http.dart' as http;

/// Gemini API key from `.env` (`GEMINI_API_KEY` or `GOOGLE_API_KEY`).
String get kGeminiApiKey {
  final fromEnv = _cleanKey(
    dotenv.env['GEMINI_API_KEY'] ?? dotenv.env['GOOGLE_API_KEY'] ?? '',
  );
  if (fromEnv.isNotEmpty) return fromEnv;
  return _cleanKey(const String.fromEnvironment('GEMINI_API_KEY'));
}

String _cleanKey(String raw) {
  var key = raw.trim();
  if (key.length >= 2 &&
      ((key.startsWith('"') && key.endsWith('"')) ||
          (key.startsWith("'") && key.endsWith("'")))) {
    key = key.substring(1, key.length - 1).trim();
  }
  return key;
}

const String _kDefaultModel = 'gemini-3.6-flash';
const List<String> _kFallbackModels = [
  'gemini-3.5-flash',
  'gemini-3.5-flash-lite',
];

/// Structured result from a Gemini text generation call.
class GeminiTextResult {
  const GeminiTextResult({required this.text, this.promptTokenCount = 0, this.candidatesTokenCount = 0});
  final String text;
  final int promptTokenCount;
  final int candidatesTokenCount;
}

/// Service that talks to the Gemini API for content extraction and quiz
/// generation. All calls are stateless — the caller provides the content and
/// prompt, Gemini returns structured text.
class GeminiService {
  GeminiService({String? apiKey, String? model})
      : _apiKey = apiKey ?? kGeminiApiKey,
        _modelName = model ?? _kDefaultModel;

  final String _apiKey;

  /// Built lazily so a local-only build never constructs an HTTP client.
  AiGatewayClient? _gateway;
  final String _modelName;

  /// Whether a quiz can be generated at all.
  ///
  /// A bundled key is no longer required: the Worker holds one. Keeping the
  /// old key check here would have disabled AI on exactly the builds that are
  /// doing the right thing by shipping without a secret.
  bool get enabled => aiGatewayAvailable || _apiKey.isNotEmpty;

  /// Coarse key type for logs — never the secret itself.
  String get keyKind {
    if (aiGatewayAvailable) return 'server-side (no key in this app)';
    if (_apiKey.startsWith('AQ.')) return 'auth key';
    if (_apiKey.startsWith('AIza')) return 'standard key';
    return 'api key';
  }

  // ---------------------------------------------------------------------------
  // Quiz generation
  // ---------------------------------------------------------------------------

  /// Generates quiz questions from extracted text and/or page images.
  ///
  /// Page images let Gemini write "What do you call / Where is" items about
  /// diagrams and photos, not only running text.
  Future<GeminiTextResult> generateQuiz({
    List<QuizSourcePage> textPages = const [],
    List<QuizSourceImage> images = const [],
    required int questionCount,
    required Set<String> questionKinds,
    required String difficulty,
    String? additionalInstructions,
    Map<int, List<QuizHighlight>> figureRegions = const {},
  }) async {
    if (!enabled) {
      throw StateError(
        'AI is not configured. Set NOTABLY_FILE_ENDPOINT so the app can reach '
        'the Worker, or add GEMINI_API_KEY for a local-only build.',
      );
    }

    final parts = <Map<String, dynamic>>[];
    for (final img in images) {
      if (img.bytes.isEmpty) continue;
      parts.add({'text': '--- Page ${img.pageIndex + 1} ---'});
      parts.add({
        'inlineData': {
          'mimeType': img.mimeType,
          'data': base64Encode(img.bytes),
        },
      });
    }

    final context = StringBuffer();
    if (textPages.isNotEmpty) {
      context.writeln(_buildDocumentContext(textPages));
    }
    if (images.isNotEmpty) {
      context.writeln(
        'Page images are attached. Read diagrams, photos, slides, arrows, '
        'and labels. Write questions from what is actually shown.',
      );
    }
    if (parts.isEmpty && context.isEmpty) {
      throw StateError('No text or images provided for quiz generation.');
    }

    parts.add({
      'text': _buildQuizPrompt(
        context: context.toString(),
        questionCount: questionCount,
        kinds: questionKinds,
        difficulty: difficulty,
        additionalInstructions: additionalInstructions,
        hasImages: images.isNotEmpty,
        figureRegions: figureRegions,
      ),
    });
    return _generateParts(parts);
  }

  /// Generates quiz questions from image bytes (PPT slides, scans, photos).
  Future<GeminiTextResult> generateQuizFromImages({
    required List<QuizSourceImage> images,
    required int questionCount,
    required Set<String> questionKinds,
    required String difficulty,
    String? additionalInstructions,
  }) {
    return generateQuiz(
      images: images,
      questionCount: questionCount,
      questionKinds: questionKinds,
      difficulty: difficulty,
      additionalInstructions: additionalInstructions,
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  String _buildDocumentContext(List<QuizSourcePage> pages) {
    final buf = StringBuffer();
    buf.writeln('The following text was extracted from a document (${pages.length} pages):');
    buf.writeln();
    for (final p in pages) {
      if (p.text.trim().isEmpty) continue;
      buf.writeln('--- Page ${p.pageIndex + 1} ---');
      buf.writeln(p.text);
      buf.writeln();
    }
    return buf.toString();
  }

  String _buildQuizPrompt({
    required String context,
    required int questionCount,
    required Set<String> kinds,
    required String difficulty,
    String? additionalInstructions,
    bool hasImages = false,
    Map<int, List<QuizHighlight>> figureRegions = const {},
  }) {
    final kindDescriptions = <String>[];
    if (kinds.contains('multipleChoice')) {
      kindDescriptions.add(
        '- Multiple choice: open with What / When / Where / Why / How / '
        'What do you call — never "Which of the following". Four parallel '
        'options of the same kind. Exactly one is correct.',
      );
    }
    if (kinds.contains('trueFalse')) {
      kindDescriptions.add(
        '- True/False: one complete claim a student could mark T/F. '
        'Never a fragment, heading, or citation.',
      );
    }
    if (kinds.contains('shortAnswer')) {
      kindDescriptions.add(
        '- Short answer: What do you call / What is / What are / Where is / '
        'Name / Identify — with a short accepted phrase. Not a fill-in-the-blank.',
      );
    }

    final visualBlock = hasImages
        ? '''
ILLUSTRATIONS AND IMAGES
Page photos are attached. Read the figures, flowcharts, labeled drawings and slide graphics for content — on diagram-heavy pages that is where the facts are.
The student answering never sees the page. So turn what the picture shows into a question that stands on its own in words.
- YES: "What do you call the inflammatory infection of the gingival tissue overlying a partially erupted tooth?"
- NO: "What is the infection labeled C in Figure 64.7?" — the student cannot see Figure 64.7.
Name the thing the picture is about, describe it in words, and ask about that. Do not invent labels that are not visible.
HIGHLIGHT
Every question must include "highlight" as one highlighter stroke over the cited LINE, in ONE column.
Two-column pages: never span the gutter. Left column is about x=0.07 w=0.40; right column x=0.53 w=0.40.
h is one line of body type (0.016–0.022). y is the top of that line (not a paragraph, table, or figure).
'''
        : '''
If the text only names a figure without describing it, skip guessing the picture. Prefer What is / What do you call questions from the prose.
Omit "highlight" unless you can see the page layout.
''';

    return '''
You are a university exam writer. Write $questionCount questions a professor would put on a midterm. Use grammatical, natural English. Rewrite awkward source phrasing; do not copy broken sentences.

Generate exactly $questionCount questions. The JSON array MUST contain $questionCount objects — returning fewer is a failure. If you are close to the length limit, write shorter explanations (2 sentences) instead of dropping questions.

HARD RULE — QUESTION KINDS
Use ONLY these kind values: ${kinds.join(', ')}.
Do not invent other kinds. Do not emit shortAnswer unless shortAnswer is in that list.

${kinds.contains('multipleChoice') ? '''HARD RULE — MULTIPLE CHOICE OPENINGS
Never write "Which of the following", "Which one of the following", or "Which of these".
Rotate the first word. The set MUST include all of these (at least two each if $questionCount >= 12, otherwise at least one each):
- What … ?   (What is / What are / What do you call / What happens)
- When … ?   (When does / When is / When should)
- Where … ?  (Where is / Where does / Where would)
- Why … ?    (Why does / Why is / Why would)
Also mix How … ? and Name / Identify.
Do not use the same opening for more than a third of the multiple-choice items.
''' : ''}
GOOD examples (only kinds you are allowed to emit):
${_quizExamplesFor(kinds)}

BAD example — never write anything like this:
{"prompt":"Which of the following is often injected, especially near the limbus?","choices":["The Eye","Patients","Panuveitis","Suspected Viral Etiology"],"explanation":"The Eye is often injected, especially near the limbus."}

$visualBlock
REQUIRED
- Prompts are complete questions or a full true/false claim.
- Fix grammar and word choice from the source.
- All four MC options must be the same type of answer.
- Scatter the right answer. correctIndex must vary across 0, 1, 2, and 3 in the set — never make every item A.
- pageIndex is the page whose text states the accepted answer. Never cite a contributors list, TOC, or title page.
- sourceQuote must appear verbatim on that page. It is checked against the file, and a quote that does not match is discarded.
- acceptedAnswer must name the thing in the SOURCE'S OWN WORDS, not a synonym or a paraphrase. The app highlights that wording on the page for the student, so "lipoteichoic acid" works and "a cell-wall sugar polymer" does not. Keep the phrasing grammatical, but do not reword the term itself.
- The highlight must cover the sentence that contains the accepted answer, not a nearby heading or author name.

EXPLANATION — facts, not grading
Write 2 short sentences of real facts about the topic: what it is, what it does, or how it differs from related structures.
Use Google Search to confirm well-known scientific or medical facts that support the source page. Never contradict the page. Never invent a dose, trial name, percentage, or statistic that is not on the page or in a standard reference.
Do not mention "correct", "wrong options", "the answer", or "this statement is true/false".
Contrast related facts in the same breath ("Lysosomes digest organelles; they do not make ATP") instead of saying an option is incorrect.
Do not repeat the question. End with "See page N."

NEVER
- Paste a source clause after "Which of the following is/are…".
- Generic options: the eye, patients, people, chapter, study, results.
- Fill-in-the-blank, cloze, "______", author lists, "et al.", DOIs.
- Inventing facts, labels, or figure parts that are not in the source.
- Questions the student cannot answer without seeing the page: never mention a figure, diagram, panel, illustration, numbered table, "labeled A/B/C", or "this page". Every question must be self-contained.
- "Which of the following" as a multiple-choice stem.
- "The correct statement is…" or any explanation that only validates the answer.

Difficulty: $difficulty (easy = definition / naming, medium = comprehension, hard = application).

Question types:
${kindDescriptions.join('\n')}

Return a JSON array only. Each element:
{
  "kind": "${kinds.isEmpty ? 'multipleChoice' : kinds.join(' | ')}",
  "prompt": "The question text",
  "choices": ["A", "B", "C", "D"],
  "correctIndex": 2,
  "acceptedAnswer": "the correct answer as a student would write it",
  "explanation": "2 sentences of facts about the topic, then See page N.",
  "pageIndex": 0,
  "sourceQuote": "the sentence from that page which states the answer, copied exactly",
  "highlight": {"x": 0.08, "y": 0.40, "w": 0.38, "h": 0.019}
}
${kinds.contains('shortAnswer') ? 'For shortAnswer, choices is []. ' : 'Do not emit shortAnswer. '}${kinds.contains('trueFalse') ? 'For trueFalse, choices must be ["True", "False"]. ' : ''}pageIndex is 0-based from the source headings.
${kinds.contains('identification') && hasImages ? '''
IDENTIFICATION (label-the-diagram items)
The student is shown the page image with a marker drawn on it and types what the marked thing is.
- Only write these for an actual figure you can SEE in an attached page image: a labelled diagram, a micrograph, a chart, an anatomical plate. Never from prose.
- "highlight" is REQUIRED and is the thing being asked about, not the passage describing it. Make it tight around the single structure — roughly 0.03–0.12 wide and tall. A box covering half the figure is useless.
- "prompt" must not name the answer. Write "What is the marked structure?" or "Name the marked layer.", never "Where is the Golgi?".
- "acceptedAnswer" is the label a student would write: "Golgi apparatus", "mitochondrion", "left ventricle".
- "choices" is [].
- If a page has no figure worth labelling, write a different kind instead. Do not invent a marker position.
- If the figure has a numbered key under it ("1 — cytolemma; 2 — pinocytotic vesicles"), make "acceptedAnswer" one of those entries copied EXACTLY. The app puts the marker on the number the book printed, so an answer that matches the key gets an exact marker and an answer that does not gets no picture at all.
${figureRegionHint(figureRegions)}''' : 'Do not emit identification.'}

SOURCE QUOTE (this is what the student is shown)
"sourceQuote" is ONE sentence copied CHARACTER FOR CHARACTER out of the page text above — the sentence that states the answer.
The app searches the real PDF for this sentence and draws a highlighter over it, so it has to match the source exactly.
- Copy it. Do not paraphrase it, tidy its grammar, shorten it, or join two sentences.
- Pick the sentence that TEACHES the answer, not one that merely mentions the term in a list or an aside.
- If the answer came from a figure, a table, or a page you cannot quote exactly, use "" instead. An empty quote is fine; an invented one is not.
highlight x/y/w/h are 0–1 fractions of the page image covering the source passage or figure. Omit highlight only if you cannot see the page.

$context
${additionalInstructions != null ? '\nAdditional instructions: $additionalInstructions' : ''}
''';
  }

  /// Tells the model where the app found pictures, and that it may not mark
  /// anything anywhere else.
  ///
  /// The app locates figures in the rendered pixels before asking for
  /// anything, so it knows something the model keeps getting wrong: which
  /// parts of a page are artwork. Handing that over is cheaper than arguing
  /// with the answer afterwards — though the answer is checked afterwards
  /// too, because a model that is told a constraint is not a model that
  /// honours it.
  @visibleForTesting
  static String figureRegionHint(Map<int, List<QuizHighlight>> regions) {
    if (regions.isEmpty) return '';
    final lines = <String>[];
    final withFigures = <int>[];
    for (final entry in regions.entries) {
      if (entry.value.isEmpty) continue;
      withFigures.add(entry.key);
      final boxes = [
        for (final box in entry.value)
          '{"x":${box.x.toStringAsFixed(2)},"y":${box.y.toStringAsFixed(2)},'
              '"w":${box.w.toStringAsFixed(2)},"h":${box.h.toStringAsFixed(2)}}',
      ].join(', ');
      lines.add('- Page ${entry.key + 1}: $boxes');
    }
    if (lines.isEmpty) {
      return '\nThe app scanned these pages and found no figure on any of '
          'them. Do not write identification items at all.\n';
    }
    final scanned = regions.keys.map((i) => i + 1).toList()..sort();
    return '\nThe app located the pictures on these pages by scanning the '
        'rendered image. These boxes are 0-1 fractions of the page:\n'
        '${lines.join('\n')}\n'
        'Your "highlight" for an identification item MUST sit inside one of '
        'the boxes listed for that page. Pages scanned without a figure '
        '(${scanned.where((p) => !withFigures.contains(p - 1)).join(', ')}) '
        'have nothing to identify — write another kind for those.\n';
  }

  /// Example JSON rows for the kinds the user actually selected.
  ///
  /// Showing a shortAnswer example when that kind is off is what made Gemini
  /// mix short-answer items into MC / T-F quizzes.
  static String _quizExamplesFor(Set<String> kinds) {
    const mc1 =
        '{"kind":"multipleChoice","prompt":"Where is ATP generated in animal cells?","choices":["Mitochondria during cellular respiration","Lysosomes during hydrolysis","The nucleus during transcription","The Golgi during packaging"],"correctIndex":0,"acceptedAnswer":"Mitochondria during cellular respiration","explanation":"Mitochondria generate ATP through cellular respiration. That energy conversion occurs at the inner mitochondrial membrane. Lysosomes hydrolyse worn-out organelles; they do not produce ATP. See page 15.","pageIndex":14,"highlight":{"x":0.53,"y":0.18,"w":0.38,"h":0.019}}';
    const mc2 =
        '{"kind":"multipleChoice","prompt":"When do mitochondria generate ATP?","choices":["During cellular respiration","During Golgi packaging","During lysosomal digestion","During nuclear transcription"],"correctIndex":0,"acceptedAnswer":"During cellular respiration","explanation":"ATP is generated during cellular respiration, the mitochondrial pathway that oxidises fuel molecules. Golgi packaging and lysosomal digestion are separate organelle functions. See page 15.","pageIndex":14,"highlight":{"x":0.08,"y":0.18,"w":0.38,"h":0.019}}';
    const mc3 =
        '{"kind":"multipleChoice","prompt":"Why do eukaryotic cells contain ribosomes?","choices":["They synthesise proteins from amino acids","They store the cell\'s genetic material","They generate ATP by respiration","They digest worn-out organelles"],"correctIndex":0,"acceptedAnswer":"They synthesise proteins from amino acids","explanation":"Ribosomes synthesise proteins from amino acids. The nucleus stores DNA, and mitochondria produce ATP by respiration. See page 14.","pageIndex":13,"highlight":{"x":0.08,"y":0.10,"w":0.38,"h":0.019}}';
    const tf =
        '{"kind":"trueFalse","prompt":"Mitochondria generate ATP through cellular respiration in animal cells.","choices":["True","False"],"correctIndex":0,"acceptedAnswer":"True","explanation":"Mitochondria generate ATP through cellular respiration. That pathway oxidises fuel molecules at the inner mitochondrial membrane. See page 15.","pageIndex":14,"highlight":{"x":0.08,"y":0.18,"w":0.38,"h":0.019}}';
    const ident =
        '{"kind":"identification","prompt":"What is the marked structure?","choices":[],"correctIndex":0,"acceptedAnswer":"Golgi apparatus","explanation":"The marked stack of flattened membrane sacs beside the nucleus is the Golgi apparatus, which packages proteins into vesicles. The rough ER, labelled to its left, is studded with ribosomes instead. See page 14.","pageIndex":13,"highlight":{"x":0.44,"y":0.31,"w":0.07,"h":0.06}}';
    const sa =
        '{"kind":"shortAnswer","prompt":"What do you call the organelle that packages proteins for transport across the membrane?","choices":[],"correctIndex":0,"acceptedAnswer":"Golgi apparatus","explanation":"The Golgi apparatus packages proteins and lipids into vesicles for delivery to other organelles or the cell surface. Cargo typically arrives from the rough endoplasmic reticulum, which synthesises those proteins. See page 14.","pageIndex":13,"highlight":{"x":0.08,"y":0.42,"w":0.38,"h":0.019}}';

    final examples = <String>[];
    if (kinds.contains('multipleChoice')) {
      examples.addAll([mc1, mc2, mc3]);
    }
    if (kinds.contains('trueFalse')) {
      examples.add(tf);
    }
    if (kinds.contains('shortAnswer')) {
      examples.add(sa);
    }
    if (kinds.contains('identification')) {
      examples.add(ident);
    }
    if (examples.isEmpty) {
      examples.addAll([mc1, mc2]);
    }
    return examples.join('\n');
  }

  Future<GeminiTextResult> _generateParts(
    List<Map<String, dynamic>> parts,
  ) async {
    // Server first. The Worker holds the key, caches identical work, and stops
    // when the month's budget is gone — none of which the client can do. The
    // direct path below stays only for a build with no Worker configured, and
    // ships a key inside the bundle, so it is not the one to prefer.
    if (aiGatewayAvailable) {
      return _generateViaGateway(parts);
    }
    Object? lastError;
    for (final model in {_modelName, ..._kFallbackModels}) {
      for (final useSearch in [true, false]) {
        try {
          return await _generateWithModel(
            model,
            parts,
            googleSearch: useSearch,
          );
        } catch (e) {
          lastError = e;
          debugPrint('Gemini $model search=$useSearch failed: $e');
          if (_isModelUnavailable(e)) break;
        }
      }
    }
    throw StateError('Gemini request failed: $lastError');
  }

  /// Sends the same content to the Worker instead of to Google.
  ///
  /// Gemini's parts list is flattened back into one prompt plus images: the
  /// gateway is vendor-neutral by design, so it takes text and pictures rather
  /// than any one provider's request shape.
  Future<GeminiTextResult> _generateViaGateway(
    List<Map<String, dynamic>> parts,
  ) async {
    final prompt = StringBuffer();
    final images = <AiGatewayImage>[];
    for (final part in parts) {
      final text = part['text'];
      if (text is String) {
        prompt.writeln(text);
        continue;
      }
      final inline = part['inlineData'];
      if (inline is Map) {
        final data = inline['data'];
        final mime = inline['mimeType'];
        if (data is String && mime is String) {
          images.add(
            AiGatewayImage(bytes: base64Decode(data), mimeType: mime),
          );
        }
      }
    }
    try {
      final result = await (_gateway ??= AiGatewayClient()).generate(
        prompt: prompt.toString(),
        images: images,
        // The old direct call asked for 65536; the gateway caps this server
        // side, and a smaller ceiling is also a smaller bill.
        maxOutputTokens: 16384,
        operation: 'quiz',
      );
      return GeminiTextResult(
        text: result.text,
        // The gateway reports cost rather than raw token counts, and nothing
        // downstream reads these beyond logging.
        promptTokenCount: 0,
        candidatesTokenCount: 0,
      );
    } on AiGatewayException catch (e) {
      // Preserved as a StateError so existing quiz error handling — including
      // the offline queue — keeps working unchanged.
      throw StateError(e.message);
    }
  }

  Future<GeminiTextResult> _generateWithModel(
    String model,
    List<Map<String, dynamic>> parts, {
    bool googleSearch = false,
  }) async {
    try {
      return await _postGenerate(
        model,
        parts,
        googleSearch: googleSearch,
        disableThinking: true,
      );
    } catch (e) {
      if (!_isThinkingConfigRejected(e)) rethrow;
      return await _postGenerate(
        model,
        parts,
        googleSearch: googleSearch,
        disableThinking: false,
      );
    }
  }

  Future<GeminiTextResult> _postGenerate(
    String model,
    List<Map<String, dynamic>> parts, {
    required bool googleSearch,
    required bool disableThinking,
  }) async {
    final uri = Uri.parse(
      'https://generativelanguage.googleapis.com/v1beta/models/'
      '$model:generateContent',
    );
    final body = jsonEncode({
      'contents': [
        {
          'role': 'user',
          'parts': parts,
        },
      ],
      'generationConfig': {
        'temperature': 0.65,
        'topP': 0.9,
        'maxOutputTokens': 65536,
        'responseMimeType': 'application/json',
        // Thinking models spend the output budget on hidden thoughts and then
        // return 5–8 questions instead of the 25 we asked for.
        if (disableThinking)
          'thinkingConfig': {'thinkingBudget': 0},
      },
      if (googleSearch)
        'tools': [
          {'google_search': <String, dynamic>{}},
        ],
    });

    var response = await http.post(
      uri,
      headers: {
        'Content-Type': 'application/json',
        'x-goog-api-key': _apiKey,
      },
      body: body,
    );

    // Auth keys (AQ.) sometimes reject x-goog-api-key and want Bearer.
    if (response.statusCode == 401 || response.statusCode == 403) {
      response = await http.post(
        uri,
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_apiKey',
        },
        body: body,
      );
    }

    if (response.statusCode >= 400) {
      throw StateError(
        'HTTP ${response.statusCode}: ${_shortGeminiError(response.body)}',
      );
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Unexpected Gemini response');
    }
    final text = _textFromGemini(decoded);
    if (text.isEmpty) {
      throw StateError('Gemini returned no text');
    }
    final usage = decoded['usageMetadata'] as Map<String, dynamic>?;
    return GeminiTextResult(
      text: text,
      promptTokenCount: (usage?['promptTokenCount'] as num?)?.toInt() ?? 0,
      candidatesTokenCount:
          (usage?['candidatesTokenCount'] as num?)?.toInt() ?? 0,
    );
  }

  String _textFromGemini(Map<String, dynamic> json) {
    final candidates = json['candidates'];
    if (candidates is! List || candidates.isEmpty) return '';
    final first = candidates.first;
    if (first is! Map) return '';
    final finish = first['finishReason'];
    if (finish is String && finish != 'STOP' && finish != 'stop') {
      debugPrint('Gemini finishReason=$finish');
    }
    final content = first['content'];
    if (content is! Map) return '';
    final parts = content['parts'];
    if (parts is! List) return '';
    final buf = StringBuffer();
    for (final part in parts) {
      if (part is! Map) continue;
      if (part['thought'] == true) continue;
      if (part['text'] is String) buf.write(part['text']);
    }
    return buf.toString();
  }

  bool _isThinkingConfigRejected(Object error) {
    final raw = error.toString().toLowerCase();
    return raw.contains('thinkingbudget') ||
        raw.contains('thinking_config') ||
        raw.contains('thinkingconfig') ||
        (raw.contains('thinking') && raw.contains('invalid'));
  }

  bool _isModelUnavailable(Object error) {
    final raw = error.toString();
    return raw.contains('HTTP 404') ||
        raw.contains('NOT_FOUND') ||
        raw.toLowerCase().contains('no longer available');
  }

  String _shortGeminiError(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is Map) {
        final err = decoded['error'] as Map;
        return '${err['status'] ?? ''} ${err['message'] ?? body}'.trim();
      }
    } catch (_) {}
    if (body.length > 180) return '${body.substring(0, 180)}…';
    return body;
  }
}

// ---------------------------------------------------------------------------
// Data classes for source content
// ---------------------------------------------------------------------------

class QuizSourcePage {
  const QuizSourcePage({required this.pageIndex, required this.text});
  final int pageIndex;
  final String text;
}

class QuizSourceImage {
  const QuizSourceImage({
    required this.pageIndex,
    required this.bytes,
    required this.mimeType,
  });
  final int pageIndex;
  final Uint8List bytes;
  final String mimeType;
}
