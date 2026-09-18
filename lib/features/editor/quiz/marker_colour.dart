/// Picks a marker colour that will be visible on the figure it lands on.
///
/// Red is the convention in an anatomy atlas and reads instantly on bone,
/// paper and pale wash — which is most plates. It disappears on the ones that
/// are themselves red: a stained micrograph, a muscle plate, a dark field.
/// Rather than pick one colour and lose half the cases, the pixels under the
/// marker decide.
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'figure_pixels.dart';
import 'quiz_models.dart';

/// The default: an atlas's own pointer colour.
const int kMarkerRed = 0xFFD32F2F;

/// Used where red would vanish — on dark ground, or on red.
const int kMarkerWhite = 0xFFFFFFFF;

/// Chooses between them for the area around [target].
///
/// Samples a band rather than a point: an arrow crosses a stretch of the
/// plate, and one pixel of white between two red ones says nothing about
/// whether the arrow will be legible.
int markerColourFor(
  Uint8List rgba,
  int width,
  int height,
  QuizHighlight target,
) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return kMarkerRed;
  }
  final cx = ((target.x + target.w / 2) * width).round();
  final cy = ((target.y + target.h / 2) * height).round();
  // Wide and shallow, because that is the shape of the arrow's approach.
  final halfW = math.max(6, (width * 0.16).round());
  final halfH = math.max(3, (height * 0.03).round());

  var r = 0, g = 0, b = 0, n = 0;
  for (var y = cy - halfH; y <= cy + halfH; y++) {
    if (y < 0 || y >= height) continue;
    for (var x = cx - halfW; x <= cx + halfW; x++) {
      if (x < 0 || x >= width) continue;
      final i = (y * width + x) * 4;
      r += rgba[i];
      g += rgba[i + 1];
      b += rgba[i + 2];
      n++;
    }
  }
  if (n == 0) return kMarkerRed;
  final red = r / n;
  final green = g / n;
  final blue = b / n;

  // Rec. 601 luma: green carries most of what the eye reads as brightness.
  final luma = 0.299 * red + 0.587 * green + 0.114 * blue;
  if (luma < 110) return kMarkerWhite;
  // Reddish ground — a stain, a muscle plate — even when it is light.
  if (red > green + 38 && red > blue + 38) return kMarkerWhite;
  return kMarkerRed;
}

/// Convenience for a rendered page: downsamples, then decides.
Future<int> markerColourOnPage(ui.Image image, QuizHighlight target) async {
  final scan = await scanPage(image);
  if (scan == null) return kMarkerRed;
  return markerColourFor(scan.rgba, scan.width, scan.height, target);
}
