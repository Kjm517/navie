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

  group('the arrow on a model-written item', () {
    /// These carry no figure — just a marker the model placed — and the marker
    /// is the structure being named, so it must not be covered. It is pointed
    /// at instead.
    Future<ByteData> paintSpot(QuizHighlight spot, {Color? arrow}) async {
      final image = await page();
      addTearDown(image.dispose);
      return render(
        QuizFigurePainter(
          image: image,
          figure: null,
          spot: spot,
          marker: const Color(0xFFE0B341),
          markerOn: const Color(0xFF1A1A1A),
          coverColor: const Color(0xFFFFFFFF),
          coverLine: const Color(0xFFDDDDDD),
          arrowColor: arrow ?? const Color(0xFFD32F2F),
        ),
        const Size(200, 200),
      );
    }

    bool hasColour(ByteData pixels, int width, Color wanted) {
      for (var i = 0; i < pixels.lengthInBytes; i += 4) {
        final r = pixels.getUint8(i);
        final g = pixels.getUint8(i + 1);
        final b = pixels.getUint8(i + 2);
        if ((r - (wanted.r * 255).round()).abs() < 24 &&
            (g - (wanted.g * 255).round()).abs() < 24 &&
            (b - (wanted.b * 255).round()).abs() < 24) {
          return true;
        }
      }
      return false;
    }

    test('draws the arrow in the colour it was given', () async {
      final pixels = await paintSpot(
        const QuizHighlight(x: 0.20, y: 0.20, w: 0.06, h: 0.05),
      );
      expect(hasColour(pixels, 200, const Color(0xFFD32F2F)), isTrue);
    });

    test('switches to white when told the ground is dark', () async {
      final pixels = await paintSpot(
        const QuizHighlight(x: 0.20, y: 0.20, w: 0.06, h: 0.05),
        arrow: const Color(0xFFFFFFFF),
      );
      expect(hasColour(pixels, 200, const Color(0xFFD32F2F)), isFalse);
    });

    test('a text-line marker is reduced instead of ringed as a long capsule',
        () async {
      // What the model actually returns often enough: a box the width of a
      // column. Ringed, it was a capsule lying across the plate.
      const lineShaped = QuizHighlight(x: 0.05, y: 0.42, w: 0.80, h: 0.02);
      final reduced = lineShaped.asStructureMarker();
      expect(reduced.w, lessThan(0.1));
      expect(reduced.h, lessThan(0.1));
      // Still where the model pointed.
      expect(reduced.x + reduced.w / 2, closeTo(0.45, 0.001));
      expect(reduced.y + reduced.h / 2, closeTo(0.43, 0.001));

      // And it paints without the capsule: an arrow is drawn either way.
      final pixels = await paintSpot(lineShaped);
      expect(hasColour(pixels, 200, const Color(0xFFD32F2F)), isTrue);
    });

    test('a marker that is already tight is left exactly as it is', () {
      const tight = QuizHighlight(x: 0.44, y: 0.31, w: 0.07, h: 0.06);
      expect(tight.asStructureMarker(), same(tight));
    });
  });

  group('a marker that is not on the figure', () {
    /// Older quizzes hold coordinates from before markers were anchored, and
    /// the crop is shifted to stay on the sheet — so a marker in the outer
    /// margin lands outside the view. Drawing to it puts an arrow in the
    /// card's margin aimed at nothing, which is what a student then tries to
    /// name.
    Future<ByteData> paintWith(QuizFigure figure) async {
      final image = await page();
      addTearDown(image.dispose);
      return render(
        QuizFigurePainter(
          image: image,
          figure: figure,
          spot: null,
          marker: const Color(0xFFE0B341),
          markerOn: const Color(0xFF1A1A1A),
          coverColor: const Color(0xFFFFFFFF),
          coverLine: const Color(0xFFDDDDDD),
          arrowColor: const Color(0xFFD32F2F),
        ),
        const Size(200, 200),
      );
    }

    bool hasRed(ByteData pixels) {
      for (var i = 0; i < pixels.lengthInBytes; i += 4) {
        if (pixels.getUint8(i) > 170 &&
            pixels.getUint8(i + 1) < 90 &&
            pixels.getUint8(i + 2) < 90) {
          return true;
        }
      }
      return false;
    }

    test('is not drawn at all', () async {
      final pixels = await paintWith(
        const QuizFigure(
          region: QuizHighlight(x: 0.1, y: 0.1, w: 0.3, h: 0.3),
          erase: [],
          targetIndex: 0,
          // Far outside the crop.
          mark: QuizHighlight(x: 0.90, y: 0.90, w: 0.03, h: 0.03),
          arrow: true,
        ),
      );
      expect(hasRed(pixels), isFalse);
    });

    test('while one inside the crop still is', () async {
      final pixels = await paintWith(
        const QuizFigure(
          region: QuizHighlight(x: 0.1, y: 0.1, w: 0.4, h: 0.4),
          erase: [],
          targetIndex: 0,
          mark: QuizHighlight(x: 0.25, y: 0.25, w: 0.04, h: 0.04),
          arrow: true,
        ),
      );
      expect(hasRed(pixels), isTrue);
    });
  });
}
