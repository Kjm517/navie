import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/editor/quiz/marker_colour.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';

/// Red is an atlas's own pointer colour and reads on almost every plate. The
/// exceptions are the plates that are themselves red, and dark fields — which
/// is exactly where a fixed colour would be invisible.
Uint8List page(int r, int g, int b, {int w = 60, int h = 60}) {
  final out = Uint8List(w * h * 4);
  for (var i = 0; i < w * h; i++) {
    out[i * 4] = r;
    out[i * 4 + 1] = g;
    out[i * 4 + 2] = b;
    out[i * 4 + 3] = 255;
  }
  return out;
}

const middle = QuizHighlight(x: 0.45, y: 0.45, w: 0.06, h: 0.06);

void main() {
  test('red on paper, bone and pale wash', () {
    expect(markerColourFor(page(252, 250, 246), 60, 60, middle), kMarkerRed);
    expect(markerColourFor(page(226, 196, 140), 60, 60, middle), kMarkerRed);
  });

  test('white on a dark field', () {
    expect(markerColourFor(page(28, 26, 34), 60, 60, middle), kMarkerWhite);
  });

  test('white on a red plate, where red would disappear', () {
    // A stained micrograph, or a muscle plate.
    expect(markerColourFor(page(206, 96, 92), 60, 60, middle), kMarkerWhite);
  });

  test('a green or blue wash keeps the red arrow', () {
    expect(markerColourFor(page(150, 205, 170), 60, 60, middle), kMarkerRed);
    expect(markerColourFor(page(150, 180, 230), 60, 60, middle), kMarkerRed);
  });

  test('falls back to red rather than throwing on a bad buffer', () {
    expect(markerColourFor(Uint8List(0), 0, 0, middle), kMarkerRed);
    expect(markerColourFor(Uint8List(10), 60, 60, middle), kMarkerRed);
  });

  test('samples around the marker, not the whole page', () {
    // Dark band across the middle, pale everywhere else: a marker in the band
    // has to see the band.
    final pixels = page(250, 250, 250);
    for (var y = 24; y < 36; y++) {
      for (var x = 0; x < 60; x++) {
        final i = (y * 60 + x) * 4;
        pixels[i] = 20;
        pixels[i + 1] = 20;
        pixels[i + 2] = 20;
      }
    }
    expect(markerColourFor(pixels, 60, 60, middle), kMarkerWhite);
    expect(
      markerColourFor(
        pixels,
        60,
        60,
        const QuizHighlight(x: 0.45, y: 0.05, w: 0.06, h: 0.06),
      ),
      kMarkerRed,
    );
  });
}
