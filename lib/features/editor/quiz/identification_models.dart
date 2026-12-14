/// One model for every way an identification item can be asked.
///
/// "Name the marked part of a diagram" used to be a single shape: a page crop
/// with every printed label blanked, one number emphasised, one word typed.
/// It now has three answer modes — numbered markers, clickable hotspots and a
/// single written answer — over two kinds of picture: the PDF's own figure,
/// and an illustration generated from it when the selected pages have none.
///
/// All of them share this model so grading, history and the painter only have
/// to understand one thing. Coordinates are 0–1 fractions of the *displayed
/// image* (the figure crop, or the generated picture), never of the PDF page:
/// a generated illustration has no page coordinates, and storing the crop's
/// own space is what lets a region survive any resize of the view.
///
/// Pure Dart on purpose. Hit-testing, marker shuffles and the ambiguity checks
/// are where a quiz silently becomes unfair, so they are pinned by tests that
/// run without a device.
library;

import 'dart:math' as math;

/// How the student answers.
enum IdentificationMode {
  /// Several numbered markers on one image, one input per number.
  markers,

  /// Tap where the named part is. Regions stay hidden until submission.
  hotspot,

  /// One marked region, one typed answer.
  written,
}

extension IdentificationModeX on IdentificationMode {
  String get label => switch (this) {
        IdentificationMode.markers => 'Numbered',
        IdentificationMode.hotspot => 'Tap the part',
        IdentificationMode.written => 'Written',
      };
}

/// Whether a picture may be shown in a quiz.
///
/// A figure read from the PDF is the book's own drawing with its own labels,
/// so it is [verified] from the start. A generated illustration starts
/// [unverified] and only becomes verified when the student accepts it in the
/// self-check; one that failed validation twice, or was rejected, is
/// [flagged] and is never asked.
enum IdentificationStatus { verified, unverified, flagged }

/// Where the picture comes from.
enum IdentificationImageKind { pdfFigure, generated }

/// A shape in normalised image space.
///
/// Hit tests take the image's aspect ratio (width / height). Distances are
/// measured in *width units* — x as given, y divided by the aspect — so a
/// circle stays round and a tolerance means the same on a tall figure as on a
/// wide one.
sealed class IdRegion {
  const IdRegion();

  /// The axis-aligned box around the shape, in normalised image space.
  IdBounds get bounds;

  /// Whether the normalised point ([x], [y]) falls on the shape, with
  /// [tolerance] in width units of slack around it.
  bool hit(double x, double y, {double aspect = 1, double tolerance = 0});

  /// Where a marker for this region is drawn.
  ({double x, double y}) get anchor {
    final b = bounds;
    return (x: (b.left + b.right) / 2, y: (b.top + b.bottom) / 2);
  }

  Map<String, dynamic> toJson();

  static IdRegion? tryParse(Object? raw) {
    if (raw is! Map) return null;
    double? at(String key) {
      final v = raw[key];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    switch (raw['shape']) {
      case 'circle':
        final cx = at('cx'), cy = at('cy'), r = at('r');
        if (cx == null || cy == null || r == null || r <= 0) return null;
        return IdCircle(cx: _unit(cx), cy: _unit(cy), r: r.clamp(0.001, 1.0));
      case 'polygon':
        final list = raw['points'];
        if (list is! List) return null;
        final points = <({double x, double y})>[];
        for (final p in list) {
          if (p is List && p.length >= 2 && p[0] is num && p[1] is num) {
            points.add((
              x: _unit((p[0] as num).toDouble()),
              y: _unit((p[1] as num).toDouble()),
            ));
          }
        }
        return points.length >= 3 ? IdPolygon(points) : null;
      default:
        final x = at('x'), y = at('y'), w = at('w'), h = at('h');
        if (x == null || y == null || w == null || h == null) return null;
        if (w <= 0 || h <= 0) return null;
        final left = _unit(x), top = _unit(y);
        // A box at the very edge (the Worker flags these as too small) is
        // clamped into the room left, never past it: a lower clamp bound
        // above the upper one throws, and that aborted the strict retry.
        final roomW = 1.0 - left, roomH = 1.0 - top;
        if (roomW <= 0 || roomH <= 0) return null;
        return IdRect(
          x: left,
          y: top,
          w: (w < 0.001 ? 0.001 : w).clamp(0.0, roomW).toDouble(),
          h: (h < 0.001 ? 0.001 : h).clamp(0.0, roomH).toDouble(),
        );
    }
  }
}

double _unit(double v) => v.clamp(0.0, 1.0).toDouble();

class IdBounds {
  const IdBounds(this.left, this.top, this.right, this.bottom);
  final double left;
  final double top;
  final double right;
  final double bottom;

  double get width => right - left;
  double get height => bottom - top;
}

class IdRect extends IdRegion {
  const IdRect({required this.x, required this.y, required this.w, required this.h});

  final double x;
  final double y;
  final double w;
  final double h;

  @override
  IdBounds get bounds => IdBounds(x, y, x + w, y + h);

  @override
  bool hit(double px, double py, {double aspect = 1, double tolerance = 0}) {
    final a = aspect <= 0 ? 1.0 : aspect;
    return px >= x - tolerance &&
        px <= x + w + tolerance &&
        py / a >= y / a - tolerance &&
        py / a <= (y + h) / a + tolerance;
  }

  @override
  Map<String, dynamic> toJson() => {'shape': 'rect', 'x': x, 'y': y, 'w': w, 'h': h};
}

class IdCircle extends IdRegion {
  /// [r] is in width units, so the circle is round on screen.
  const IdCircle({required this.cx, required this.cy, required this.r});

  final double cx;
  final double cy;
  final double r;

  @override
  IdBounds get bounds => IdBounds(cx - r, cy - r, cx + r, cy + r);

  @override
  ({double x, double y}) get anchor => (x: cx, y: cy);

  @override
  bool hit(double px, double py, {double aspect = 1, double tolerance = 0}) {
    final a = aspect <= 0 ? 1.0 : aspect;
    final dx = px - cx;
    final dy = (py - cy) / a;
    return math.sqrt(dx * dx + dy * dy) <= r + tolerance;
  }

  @override
  Map<String, dynamic> toJson() => {'shape': 'circle', 'cx': cx, 'cy': cy, 'r': r};
}

class IdPolygon extends IdRegion {
  const IdPolygon(this.points);

  final List<({double x, double y})> points;

  @override
  IdBounds get bounds {
    var l = 1.0, t = 1.0, r = 0.0, b = 0.0;
    for (final p in points) {
      l = math.min(l, p.x);
      t = math.min(t, p.y);
      r = math.max(r, p.x);
      b = math.max(b, p.y);
    }
    return IdBounds(l, t, r, b);
  }

  @override
  bool hit(double px, double py, {double aspect = 1, double tolerance = 0}) {
    final a = aspect <= 0 ? 1.0 : aspect;
    final x = px, y = py / a;
    // Ray casting in width units.
    var inside = false;
    for (var i = 0, j = points.length - 1; i < points.length; j = i++) {
      final xi = points[i].x, yi = points[i].y / a;
      final xj = points[j].x, yj = points[j].y / a;
      final crosses = (yi > y) != (yj > y) &&
          x < (xj - xi) * (y - yi) / ((yj - yi) == 0 ? 1e-12 : (yj - yi)) + xi;
      if (crosses) inside = !inside;
    }
    if (inside || tolerance <= 0) return inside;
    for (var i = 0, j = points.length - 1; i < points.length; j = i++) {
      final d = _segmentDistance(
        x, y, points[j].x, points[j].y / a, points[i].x, points[i].y / a,
      );
      if (d <= tolerance) return true;
    }
    return false;
  }

  @override
  Map<String, dynamic> toJson() => {
        'shape': 'polygon',
        'points': [for (final p in points) [p.x, p.y]],
      };
}

double _segmentDistance(
  double px, double py, double ax, double ay, double bx, double by,
) {
  final dx = bx - ax, dy = by - ay;
  final len2 = dx * dx + dy * dy;
  var t = len2 == 0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / len2;
  t = t.clamp(0.0, 1.0);
  final cx = ax + t * dx - px, cy = ay + t * dy - py;
  return math.sqrt(cx * cx + cy * cy);
}

/// How much two regions share, as a fraction of the smaller one's box.
///
/// Measured on bounding boxes in width units. Coarse for polygons, which is
/// the safe direction: it can only over-report an overlap, so the worst case
/// is a diagram flagged for review that was in fact fine.
double regionOverlap(IdRegion a, IdRegion b, {double aspect = 1}) {
  final ar = aspect <= 0 ? 1.0 : aspect;
  final ab = a.bounds, bb = b.bounds;
  final w = math.min(ab.right, bb.right) - math.max(ab.left, bb.left);
  final h = (math.min(ab.bottom, bb.bottom) - math.max(ab.top, bb.top)) / ar;
  if (w <= 0 || h <= 0) return 0;
  final areaA = ab.width * ab.height / ar;
  final areaB = bb.width * bb.height / ar;
  final smaller = math.min(areaA, areaB);
  return smaller <= 0 ? 0 : (w * h) / smaller;
}

/// One part of the picture that can be asked about.
class IdentificationTarget {
  const IdentificationTarget({
    required this.id,
    required this.answer,
    required this.region,
    this.synonyms = const [],
    this.marker = 0,
  });

  /// Stable across marker shuffles; answers are keyed by it, never by number.
  final String id;
  final String answer;
  final List<String> synonyms;
  final IdRegion region;

  /// The number painted on the picture, 1-based. Purely presentational.
  final int marker;

  IdentificationTarget withMarker(int value) => IdentificationTarget(
        id: id,
        answer: answer,
        region: region,
        synonyms: synonyms,
        marker: value,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'answer': answer,
        if (synonyms.isNotEmpty) 'synonyms': synonyms,
        'region': region.toJson(),
        'marker': marker,
      };

  static IdentificationTarget? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final answer = raw['answer'];
    final region = IdRegion.tryParse(raw['region']);
    if (id is! String || answer is! String || region == null) return null;
    if (answer.trim().isEmpty) return null;
    final syn = raw['synonyms'];
    return IdentificationTarget(
      id: id,
      answer: answer,
      region: region,
      synonyms: [
        if (syn is List)
          for (final s in syn)
            if (s is String && s.trim().isNotEmpty) s,
      ],
      marker: (raw['marker'] as num?)?.toInt() ?? 0,
    );
  }
}

/// The picture: the book's own figure, or an illustration drawn from it.
class IdentificationImage {
  const IdentificationImage({
    required this.kind,
    required this.pageIndex,
    required this.crop,
    this.assetKey,
    this.aspect = 0,
    this.covers = const [],
  });

  final IdentificationImageKind kind;

  /// The page the figure (or the reference for a generated one) is on.
  final int pageIndex;

  /// The original figure, in 0–1 *page* space as `[x, y, w, h]`.
  ///
  /// For a PDF figure this is what is shown. For a generated one it is kept as
  /// the comparison asset: the self-check puts the two side by side.
  final List<double> crop;

  /// R2 key of a generated illustration, relative to the user's prefix.
  final String? assetKey;

  /// Width / height of the displayed image; 0 when not yet known (a PDF crop
  /// learns it from the rendered page).
  final double aspect;

  /// Boxes painted over before display — the figure's printed labels.
  final List<IdRegion> covers;

  bool get isGenerated => kind == IdentificationImageKind.generated;

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'pageIndex': pageIndex,
        'crop': crop,
        if (assetKey != null) 'assetKey': assetKey,
        if (aspect > 0) 'aspect': aspect,
        if (covers.isNotEmpty) 'covers': [for (final c in covers) c.toJson()],
      };

  static IdentificationImage? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final kind = IdentificationImageKind.values
        .where((k) => k.name == raw['kind'])
        .firstOrNull;
    final page = (raw['pageIndex'] as num?)?.toInt();
    final cropRaw = raw['crop'];
    if (kind == null || page == null || page < 0) return null;
    final crop = <double>[
      if (cropRaw is List)
        for (final v in cropRaw.take(4))
          if (v is num) v.toDouble(),
    ];
    if (crop.length != 4) return null;
    final assetKey = raw['assetKey'];
    if (kind == IdentificationImageKind.generated &&
        (assetKey is! String || assetKey.isEmpty)) {
      return null;
    }
    final coversRaw = raw['covers'];
    return IdentificationImage(
      kind: kind,
      pageIndex: page,
      crop: crop,
      assetKey: assetKey is String ? assetKey : null,
      aspect: (raw['aspect'] as num?)?.toDouble() ?? 0,
      covers: [
        if (coversRaw is List)
          for (final c in coversRaw) ?IdRegion.tryParse(c),
      ],
    );
  }
}

/// Default tap tolerance for hotspots, in width units (3% of the image).
const double kHotspotTolerance = 0.03;

/// Most parts one numbered-marker item asks about. More than this and the
/// question turns into a worksheet that one timer slot cannot fairly hold.
const int kMaxMarkersPerItem = 6;

/// Most parts one hotspot item asks the student to find.
const int kMaxHotspotsPerItem = 3;

class IdentificationItem {
  const IdentificationItem({
    required this.mode,
    required this.image,
    required this.targets,
    required this.asked,
    this.status = IdentificationStatus.verified,
    this.tolerance = kHotspotTolerance,
    this.issues = const [],
  });

  final IdentificationMode mode;
  final IdentificationImage image;

  /// Every part drawn on the picture. All of them are covered (on a PDF
  /// figure) so a neighbour cannot give the answer away; only [asked] are
  /// graded.
  final List<IdentificationTarget> targets;

  /// Target ids this item asks about, in the order they are asked.
  final List<String> asked;

  final IdentificationStatus status;

  /// Hotspot slack, in width units.
  final double tolerance;

  /// Why validation flagged it, for the self-check and history.
  final List<String> issues;

  List<IdentificationTarget> get askedTargets => [
        for (final id in asked) ?targetById(id),
      ];

  IdentificationTarget? targetById(String id) {
    for (final t in targets) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// Usable in a quiz: verified, and every asked target exists.
  bool get publishable =>
      status == IdentificationStatus.verified &&
      asked.isNotEmpty &&
      askedTargets.length == asked.length;

  IdentificationItem copyWith({
    IdentificationMode? mode,
    List<IdentificationTarget>? targets,
    List<String>? asked,
    IdentificationStatus? status,
    List<String>? issues,
    IdentificationImage? image,
  }) =>
      IdentificationItem(
        mode: mode ?? this.mode,
        image: image ?? this.image,
        targets: targets ?? this.targets,
        asked: asked ?? this.asked,
        status: status ?? this.status,
        tolerance: tolerance,
        issues: issues ?? this.issues,
      );

  /// Renumbers the markers at random. Answers are keyed by target id, so the
  /// mapping a student is graded on cannot change — only which number points
  /// at which part. Done per attempt so a retake is not answered by rote.
  IdentificationItem withShuffledMarkers(math.Random random) {
    // The asked parts share 1..N among themselves, so the numbers drawn on
    // the figure (only asked parts are numbered) run without gaps and match
    // the answer fields; the others take the numbers after them.
    final askedIds = asked.toSet();
    final askedCount = targets.where((t) => askedIds.contains(t.id)).length;
    final low = [for (var i = 1; i <= askedCount; i++) i]..shuffle(random);
    final high = [for (var i = askedCount + 1; i <= targets.length; i++) i]..shuffle(random);
    var a = 0, h = 0;
    return copyWith(
      targets: [
        for (final t in targets)
          t.withMarker(askedIds.contains(t.id) ? low[a++] : high[h++]),
      ],
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'image': image.toJson(),
        'targets': [for (final t in targets) t.toJson()],
        'asked': asked,
        'status': status.name,
        'tolerance': tolerance,
        if (issues.isNotEmpty) 'issues': issues,
      };

  static IdentificationItem? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final mode = IdentificationMode.values
        .where((m) => m.name == raw['mode'])
        .firstOrNull;
    final image = IdentificationImage.tryParse(raw['image']);
    final targetsRaw = raw['targets'];
    if (mode == null || image == null || targetsRaw is! List) return null;
    final targets = [
      for (final t in targetsRaw) ?IdentificationTarget.tryParse(t),
    ];
    if (targets.isEmpty) return null;
    final askedRaw = raw['asked'];
    final ids = {for (final t in targets) t.id};
    final asked = [
      if (askedRaw is List)
        for (final a in askedRaw)
          if (a is String && ids.contains(a)) a,
    ];
    if (asked.isEmpty) return null;
    final issuesRaw = raw['issues'];
    return IdentificationItem(
      mode: mode,
      image: image,
      targets: targets,
      asked: asked,
      status: IdentificationStatus.values
              .where((s) => s.name == raw['status'])
              .firstOrNull ??
          // Unknown status reads as unverified: never publish what cannot be
          // shown to have been checked.
          IdentificationStatus.unverified,
      tolerance: (raw['tolerance'] as num?)?.toDouble() ?? kHotspotTolerance,
      issues: [
        if (issuesRaw is List)
          for (final i in issuesRaw)
            if (i is String) i,
      ],
    );
  }
}

/// Validation problems found in a set of located targets.
///
/// Used both on a generated illustration (after the vision model located the
/// parts) and on a PDF figure's covered labels.
List<String> identificationIssues(
  List<IdentificationTarget> targets, {
  double aspect = 1,
  double maxOverlap = 0.35,
  double minSize = 0.012,
}) {
  final issues = <String>[];
  if (targets.isEmpty) return ['No parts were located.'];
  final seen = <String>{};
  for (final t in targets) {
    final key = t.answer.trim().toLowerCase();
    if (!seen.add(key)) issues.add('"${t.answer}" is marked twice.');
    final b = t.region.bounds;
    if (b.width < minSize || b.height < minSize) {
      issues.add('"${t.answer}" is too small to point at.');
    }
  }
  for (var i = 0; i < targets.length; i++) {
    for (var j = i + 1; j < targets.length; j++) {
      if (regionOverlap(targets[i].region, targets[j].region, aspect: aspect) >
          maxOverlap) {
        issues.add(
          '"${targets[i].answer}" and "${targets[j].answer}" overlap, so a '
          'marker or tap could mean either.',
        );
      }
    }
  }
  return issues;
}

/// What the picture shows before the student has answered.
///
/// The painter draws only this. Keeping the decision in a pure function is
/// what makes "nothing leaks before submission" testable: no answer text and
/// no hotspot region appears in it until [revealed] is true.
class IdentificationPaintPlan {
  const IdentificationPaintPlan({
    required this.covers,
    required this.markers,
    required this.answerRegions,
    required this.labels,
  });

  /// Painted over (PDF labels; on a hotspot item, also the blanks to tap).
  final List<IdRegion> covers;

  /// Numbered markers: (number, where, emphasised).
  final List<({int number, IdRegion region, bool emphasised})> markers;

  /// Shown only after submission: the regions that were correct.
  final List<IdRegion> answerRegions;

  /// Answer words drawn on the picture — only after submission.
  final List<({String text, IdRegion region})> labels;

  static IdentificationPaintPlan forItem(
    IdentificationItem item, {
    required bool revealed,
  }) {
    final askedIds = item.asked.toSet();
    final markers = <({int number, IdRegion region, bool emphasised})>[];
    switch (item.mode) {
      case IdentificationMode.markers:
        // Numbers only for the parts the question has fields for; the other
        // labels stay covered (covers below) but unnumbered.
        for (final t in item.targets) {
          if (!askedIds.contains(t.id)) continue;
          markers.add((number: t.marker, region: t.region, emphasised: true));
        }
      case IdentificationMode.written:
        // One marked region: the asked target is numbered and emphasised,
        // the others keep their numbers so the student can orient by them.
        for (final t in item.targets) {
          markers.add((
            number: t.marker,
            region: t.region,
            emphasised: askedIds.contains(t.id),
          ));
        }
      case IdentificationMode.hotspot:
        // Nothing points at anything: pointing is the answer.
        break;
    }
    // Marker 0: the picture's own arrows point at it; paint nothing.
    markers.removeWhere((m) => m.number <= 0);
    return IdentificationPaintPlan(
      covers: item.image.covers,
      markers: markers,
      answerRegions: revealed
          ? [for (final t in item.askedTargets) t.region]
          : const [],
      labels: revealed
          ? [for (final t in item.askedTargets) (text: t.answer, region: t.region)]
          : const [],
    );
  }
}
