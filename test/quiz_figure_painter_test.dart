import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/editor/quiz/quiz_figure_view.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';

/// Paints [painter] at [size] and hands back the pixels.
Future<ByteData> render(CustomPainter painter, Size size) async {
  final recorder = ui.PictureRecorder();
  painter.paint(Canvas(recorder), size);
  final image = await recorder
      .endRecording()
      .toImage(size.width.round(), size.height.round());
  final data = await image.toByteData();
  image.dispose();
  return data!;
}

int luminanceAt(ByteData pixels, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return (pixels.getUint8(i) + pixels.getUint8(i + 1) + pixels.getUint8(i + 2)) ~/
      3;
}

/// A white page with two black marks: one standing in for a printed callout
/// number, one for a line of the key beneath the figure.
Future<ui.Image> page() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 100, 100),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  canvas.drawRect(
    const Rect.fromLTWH(20, 20, 8, 8),
    Paint()..color = const Color(0xFF000000),
  );
  canvas.drawRect(
    const Rect.fromLTWH(20, 80, 40, 8),
    Paint()..color = const Color(0xFF000000),
  );
  return recorder.endRecording().toImage(100, 100);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const whole = QuizHighlight(x: 0, y: 0, w: 1, h: 1);
  const callout = QuizHighlight(x: 0.20, y: 0.20, w: 0.08, h: 0.08);
  const keyLine = QuizHighlight(x: 0.20, y: 0.80, w: 0.40, h: 0.08);

  QuizFigurePainter painter(QuizFigure figure, ui.Image image) =>
      QuizFigurePainter(
        image: image,
        figure: figure,
        spot: null,
        marker: const Color(0xFFE0B341),
        markerOn: const Color(0xFF1A1A1A),
        coverColor: const Color(0xFFFFFFFF),
        coverLine: const Color(0xFFDDDDDD),
      );

  test('a ringed callout stays readable, and the key does not', () async {
    final image = await page();
    addTearDown(image.dispose);
    final pixels = await render(
      painter(
        const QuizFigure(
          region: whole,
          erase: [keyLine],
          targetIndex: 0,
          mark: callout,
        ),
        image,
      ),
      const Size(100, 100),
    );

    // The number the question asks about is the question — it has to survive.
    expect(luminanceAt(pixels, 100, 24, 24), lessThan(140));
    // The key would hand over every answer, so it is painted out.
    expect(luminanceAt(pixels, 100, 40, 84), greaterThan(200));
  });

  test('a labelled diagram still covers its labels', () async {
    final image = await page();
    addTearDown(image.dispose);
    final pixels = await render(
      painter(
        const QuizFigure(region: whole, erase: [callout], targetIndex: 0),
        image,
      ),
      const Size(100, 100),
    );

    // No mark, so this is the other kind: the printed word is the answer and
    // must be hidden. The badge is drawn to the left of the box, so sample
    // inside it.
    expect(luminanceAt(pixels, 100, 25, 24), greaterThan(200));
  });
}
