import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/ai/gemini_service.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';

/// The app finds the pictures before it asks for anything, so the model is
/// told where they are. A mistake here is silent — the model simply gets bad
/// directions and the bill still arrives — so the wording is pinned down.
void main() {
  const plate = QuizHighlight(x: 0.10, y: 0.12, w: 0.60, h: 0.50);

  test('says nothing when no page was scanned', () {
    expect(GeminiService.figureRegionHint(const {}), isEmpty);
  });

  test('lists the boxes it found, by printed page number', () {
    final hint = GeminiService.figureRegionHint({
      13: const [plate],
      14: const [],
    });
    expect(hint, contains('Page 14:'));
    expect(hint, contains('"x":0.10'));
    // Page 15 was scanned and had nothing, so it is named as off limits.
    expect(hint, contains('15'));
    expect(hint, contains('MUST sit inside'));
  });

  test('tells the model to write none at all when nothing was found', () {
    final hint = GeminiService.figureRegionHint({
      13: const [],
      14: const [],
    });
    expect(hint, contains('no figure'));
    expect(hint, contains('Do not write identification'));
  });
}
