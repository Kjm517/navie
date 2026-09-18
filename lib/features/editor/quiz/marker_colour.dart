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

/// Which side the arrow flies in from.
enum MarkerApproach { left, right, above, below }

/// How the marker should be drawn on this particular plate.
class MarkerPlan {
  const MarkerPlan({required this.colour, required this.approach});

  final int colour;
  final MarkerApproach approach;
}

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

/// Where the arrow should come from, given what surrounds [target].
///
/// An arrow laid across the drawing is read as part of it — a leader line, a
/// vessel, an axis. Coming in over the emptiest side keeps it obviously
/// foreign to the plate, which is the whole job of a marker.
MarkerApproach approachFor(
  Uint8List rgba,
  int width,
  int height,
  QuizHighlight target,
) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return MarkerApproach.right;
  }
  final cx = ((target.x + target.w / 2) * width).round();
  final cy = ((target.y + target.h / 2) * height).round();
  final reach = math.max(8, (width * 0.22).round());
  final band = math.max(2, (height * 0.02).round());

  /// How much of the run from the target outwards is plain paper.
  double emptiness(int dx, int dy) {
    var plain = 0, seen = 0;
    for (var step = 2; step <= reach; step++) {
      for (var offset = -band; offset <= band; offset++) {
        final x = cx + dx * step + (dx == 0 ? offset : 0);
        final y = cy + dy * step + (dy == 0 ? offset : 0);
        if (x < 0 || y < 0 || x >= width || y >= height) continue;
        final i = (y * width + x) * 4;
        final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
        seen++;
        // Near-white, and near-neutral: the margin of a printed page.
        if (r > 228 && g > 228 && b > 228) plain++;
      }
    }
    // An approach that runs off the page immediately is not an approach.
    if (seen < reach) return 0;
    return plain / seen;
  }

  final scores = {
    MarkerApproach.right: emptiness(1, 0),
    MarkerApproach.left: emptiness(-1, 0),
    MarkerApproach.below: emptiness(0, 1),
    MarkerApproach.above: emptiness(0, -1),
  };
  var best = MarkerApproach.right;
  var bestScore = -1.0;
  scores.forEach((approach, score) {
    // Ties go to the earlier entry, which puts the horizontal approaches
    // first: a sideways arrow reads better than one standing on end.
    if (score > bestScore + 0.02) {
      bestScore = score;
      best = approach;
    }
  });
  return best;
}

/// Convenience for a rendered page: downsamples once, then decides both.
Future<MarkerPlan> markerPlanOnPage(
  ui.Image image,
  QuizHighlight target,
) async {
  final scan = await scanPage(image);
  if (scan == null) {
    return const MarkerPlan(
      colour: kMarkerRed,
      approach: MarkerApproach.right,
    );
  }
  return MarkerPlan(
    colour: markerColourFor(scan.rgba, scan.width, scan.height, target),
    approach: approachFor(scan.rgba, scan.width, scan.height, target),
  );
}
