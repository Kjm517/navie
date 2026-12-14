import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/design.dart';
import '../../../core/db/database.dart';
import '../providers.dart';
import 'identification_art_service.dart';
import 'quiz_models.dart';

/// The picture of an identification item, in any of its three modes.
///
/// Draws only what [IdentificationPaintPlan] allows: covers and numbered
/// markers before submission, the correct regions and their names after. On
/// a hotspot item nothing points at anything until the student has answered,
/// and taps are reported in the image's own 0–1 space, so grading is the
/// same whatever size the card is drawn at.
class IdentificationView extends ConsumerStatefulWidget {
  const IdentificationView({
    super.key,
    required this.documentId,
    required this.item,
    required this.revealed,
    this.height = 260,
    this.taps = const [],
    this.onTap,
    this.onAspect,
    this.showOriginal = false,
    this.originalCovers,
    this.onLoaded,
  });

  final String documentId;
  final IdentificationItem item;
  final bool revealed;
  final double height;

  /// Hotspot taps so far, with whether each was right (null before grading).
  final List<({double x, double y, bool? correct})> taps;

  /// Called with a normalised tap on a hotspot item.
  final void Function(double x, double y)? onTap;

  /// Reports the displayed image's width / height once it is known.
  final ValueChanged<double>? onAspect;

  /// Draw the original PDF figure (labels covered) instead of the item's
  /// picture — the comparison half of the self-check.
  final bool showOriginal;

  /// Label boxes to cover on the original, in its crop's 0–1 space, when
  /// they differ from the item's own covers (a generated item has none of the
  /// PDF figure's). Null uses [IdentificationImage.covers].
  final List<IdRegion>? originalCovers;

  /// Called after each load with whether a picture is now shown.
  final ValueChanged<bool>? onLoaded;

  @override
  ConsumerState<IdentificationView> createState() => _IdentificationViewState();
}

class _IdentificationViewState extends ConsumerState<IdentificationView> {
  ui.Image? _image;

  /// The part of [_image] that is the picture, in its pixels.
  Rect? _src;
  bool _loading = true;

  /// Whether [_image] is the original figure. Painting follows what was
  /// actually loaded, not the toggle: during a switch the toggle has moved
  /// on while the old picture is still on screen.
  bool _imageIsOriginal = false;

  /// Bumped per load; a load finishing after a newer one started is dropped.
  int _request = 0;

  /// Per cover, the paper colour around it, so a blank reads as an empty
  /// label slot on the figure rather than a dark box stamped over it.
  List<Color>? _coverColours;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void didUpdateWidget(IdentificationView old) {
    super.didUpdateWidget(old);
    if (old.item.image.assetKey != widget.item.image.assetKey ||
        old.item.image.pageIndex != widget.item.image.pageIndex ||
        old.showOriginal != widget.showOriginal) {
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final request = ++_request;
    final image = widget.item.image;
    final original = widget.showOriginal || !image.isGenerated;
    final covers = widget.showOriginal
        ? (widget.originalCovers ?? image.covers)
        : image.covers;
    ui.Image? decoded;
    Rect? src;
    List<Color>? colours;
    try {
      if (!original) {
        final bytes = await ref
            .read(identificationArtServiceProvider)
            .imageBytes(image.assetKey!);
        if (bytes != null) {
          final codec = await ui.instantiateImageCodec(bytes);
          try {
            decoded = (await codec.getNextFrame()).image;
          } finally {
            codec.dispose();
          }
          src = Rect.fromLTWH(0, 0, decoded.width.toDouble(), decoded.height.toDouble());
        }
      } else {
        final pages =
            await ref.read(pageRepositoryProvider).getPages(widget.documentId);
        NotePage? page;
        for (final row in pages) {
          if (row.pageIndex == image.pageIndex) page = row;
        }
        if (page != null && mounted) {
          final dpr = MediaQuery.devicePixelRatioOf(context);
          final width = MediaQuery.sizeOf(context).width;
          final cropW = image.crop[2].clamp(0.05, 1.0);
          // Capped: a page is decoded whole, and on web that texture is GPU
          // memory; too many of them lose the WebGL context (white flashes).
          final target = (width * dpr / cropW).clamp(900.0, 2400.0);
          decoded = await ref
              .read(pageBackgroundServiceProvider)
              .loadThumbnail(page, targetWidth: target);
          if (decoded != null) {
            final c = image.crop;
            src = Rect.fromLTWH(
              c[0] * decoded.width,
              c[1] * decoded.height,
              c[2] * decoded.width,
              c[3] * decoded.height,
            );
          }
        }
      }
      if (decoded != null && src != null && covers.isNotEmpty) {
        colours = await _sampleCoverColours(decoded, src, covers);
      }
    } catch (e) {
      // A dropped connection or an undecodable file: show "unavailable"
      // rather than a spinner that never stops.
      debugPrint('Identification figure failed to load: $e');
      decoded?.dispose();
      decoded = null;
      src = null;
      colours = null;
    }
    if (!mounted || request != _request) {
      decoded?.dispose();
      return;
    }
    setState(() {
      _image?.dispose();
      _image = decoded;
      _src = src;
      _coverColours = colours;
      _imageIsOriginal = widget.showOriginal;
      _loading = false;
    });
    widget.onLoaded?.call(decoded != null);
    if (src != null && src.height > 0) widget.onAspect?.call(src.width / src.height);
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  /// The most common colour on a thin ring just outside each cover.
  ///
  /// Most common, not average: the ring crosses leader lines and the edge of
  /// the drawing, and averaging those in gives a muddy grey patch.
  static Future<List<Color>?> _sampleCoverColours(
    ui.Image image,
    Rect src,
    List<IdRegion> covers,
  ) async {
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    final w = image.width, h = image.height;
    Color sample(IdRegion region) {
      final b = region.bounds;
      final l = (src.left + b.left * src.width).floor() - 3;
      final t = (src.top + b.top * src.height).floor() - 3;
      final r = (src.left + b.right * src.width).ceil() + 3;
      final btm = (src.top + b.bottom * src.height).ceil() + 3;
      final counts = <int, int>{};
      final sums = <int, List<int>>{};
      void at(int x, int y) {
        if (x < 0 || y < 0 || x >= w || y >= h) return;
        final i = (y * w + x) * 4;
        final cr = data.getUint8(i), cg = data.getUint8(i + 1), cb = data.getUint8(i + 2);
        final key = (cr >> 4) << 8 | (cg >> 4) << 4 | cb >> 4;
        counts[key] = (counts[key] ?? 0) + 1;
        final acc = sums.putIfAbsent(key, () => [0, 0, 0]);
        acc[0] += cr;
        acc[1] += cg;
        acc[2] += cb;
      }

      final step = math.max(1, ((r - l) + (btm - t)) ~/ 120);
      for (var x = l; x <= r; x += step) {
        at(x, t);
        at(x, btm);
      }
      for (var y = t; y <= btm; y += step) {
        at(l, y);
        at(r, y);
      }
      if (counts.isEmpty) return const Color(0xFFFFFFFF);
      final best = counts.entries.reduce((a, b) => a.value >= b.value ? a : b);
      final acc = sums[best.key]!;
      return Color.fromARGB(
        255,
        acc[0] ~/ best.value,
        acc[1] ~/ best.value,
        acc[2] ~/ best.value,
      );
    }

    return [for (final c in covers) sample(c)];
  }

  Rect _dest(Size size) {
    final src = _src!;
    final scale = (size.width / src.width) < (size.height / src.height)
        ? size.width / src.width
        : size.height / src.height;
    final w = src.width * scale, h = src.height * scale;
    return Rect.fromLTWH((size.width - w) / 2, (size.height - h) / 2, w, h);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final image = _image;
    final hotspot = widget.item.mode == IdentificationMode.hotspot;
    return Container(
      height: widget.height,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: t.surfaceAlt,
        borderRadius: BorderRadius.circular(Radii.control),
        border: Border.all(color: t.line),
      ),
      child: _loading
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : image == null || _src == null
              ? Center(
                  child: Text(
                    'Figure unavailable',
                    style: TextStyle(color: t.textMuted),
                  ),
                )
              : LayoutBuilder(
                  builder: (context, box) {
                    final size = Size(box.maxWidth, box.maxHeight);
                    final dest = _dest(size);
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: !hotspot || widget.revealed || widget.onTap == null
                          ? null
                          : (d) {
                              final p = d.localPosition;
                              if (!dest.contains(p)) return;
                              widget.onTap!(
                                (p.dx - dest.left) / dest.width,
                                (p.dy - dest.top) / dest.height,
                              );
                            },
                      // Excluded from semantics: the painted regions must not
                      // reach a screen reader's tree before submission either.
                      child: ExcludeSemantics(
                        child: CustomPaint(
                          size: size,
                          painter: _IdentificationPainter(
                            image: image,
                            src: _src!,
                            dest: dest,
                            plan: _imageIsOriginal
                                ? IdentificationPaintPlan(
                                    covers: widget.originalCovers ??
                                        widget.item.image.covers,
                                    markers: const [],
                                    answerRegions: const [],
                                    labels: const [],
                                  )
                                : IdentificationPaintPlan.forItem(
                                    widget.item,
                                    revealed: widget.revealed,
                                  ),
                            taps: _imageIsOriginal ? const [] : widget.taps,
                            coverColours: _coverColours,
                            marker: t.premium,
                            markerOn: t.premiumOn,
                            cover: t.surface,
                            coverLine: t.line,
                            good: t.premiumText,
                            bad: t.textMuted,
                            labelText: t.text,
                          ),
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

class _IdentificationPainter extends CustomPainter {
  _IdentificationPainter({
    required this.image,
    required this.src,
    required this.dest,
    required this.plan,
    required this.taps,
    required this.marker,
    required this.markerOn,
    required this.cover,
    required this.coverLine,
    required this.good,
    required this.bad,
    required this.labelText,
    this.coverColours,
  });

  final ui.Image image;
  final Rect src;
  final Rect dest;
  final IdentificationPaintPlan plan;
  final List<({double x, double y, bool? correct})> taps;
  final Color marker;
  final Color markerOn;
  final Color cover;
  final Color coverLine;
  final Color good;
  final Color bad;
  final Color labelText;
  final List<Color>? coverColours;

  Rect _rect(IdRegion r) {
    final b = r.bounds;
    return Rect.fromLTRB(
      dest.left + b.left * dest.width,
      dest.top + b.top * dest.height,
      dest.left + b.right * dest.width,
      dest.top + b.bottom * dest.height,
    );
  }

  Path _path(IdRegion r) {
    switch (r) {
      case IdRect():
        return Path()
          ..addRRect(RRect.fromRectAndRadius(_rect(r), const Radius.circular(4)));
      case IdCircle(:final cx, :final cy, r: final radius):
        return Path()
          ..addOval(Rect.fromCircle(
            center: Offset(dest.left + cx * dest.width, dest.top + cy * dest.height),
            radius: radius * dest.width,
          ));
      case IdPolygon(:final points):
        final path = Path();
        for (var i = 0; i < points.length; i++) {
          final o = Offset(
            dest.left + points[i].x * dest.width,
            dest.top + points[i].y * dest.height,
          );
          i == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
        }
        return path..close();
    }
  }

  void _text(Canvas canvas, String text, Offset center, Color color, double size,
      {FontWeight weight = FontWeight.w700}) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: color, fontSize: size, fontWeight: weight),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: dest.width);
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      src,
      dest,
      Paint()..filterQuality = FilterQuality.medium,
    );
    // Printed labels: painted over, every one, so no neighbour gives the
    // answer away.
    for (var i = 0; i < plan.covers.length; i++) {
      final r = _rect(plan.covers[i]).inflate(1.5);
      final sampled = coverColours != null && i < coverColours!.length
          ? coverColours![i]
          : null;
      final fill = sampled ?? cover;
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, const Radius.circular(3)),
        Paint()..color = fill,
      );
      // A faint outline in the figure's own ink tone marks the blank without
      // turning it into a block: darker than light paper, lighter than dark.
      final outline = sampled == null
          ? coverLine
          : (sampled.computeLuminance() > 0.5
                ? sampled.withValues(alpha: 1).darken(0.28)
                : sampled.lighten(0.28));
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, const Radius.circular(3)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = outline,
      );
    }
    for (final m in plan.markers) {
      final a = m.region.anchor;
      final center = Offset(dest.left + a.x * dest.width, dest.top + a.y * dest.height);
      final radius = m.emphasised ? 13.0 : 10.0;
      canvas.drawCircle(
        center,
        radius,
        Paint()..color = m.emphasised ? marker : coverLine,
      );
      _text(canvas, '${m.number}', center, m.emphasised ? markerOn : labelText,
          m.emphasised ? 13 : 11);
    }
    for (final region in plan.answerRegions) {
      canvas.drawPath(
        _path(region),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = marker,
      );
    }
    for (final label in plan.labels) {
      final r = _rect(label.region);
      final tp = TextPainter(
        text: TextSpan(
          text: label.text,
          style: TextStyle(
            color: markerOn,
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: dest.width * 0.6);
      final at = Offset(
        (r.center.dx - tp.width / 2).clamp(dest.left, dest.right - tp.width),
        (r.bottom + 4).clamp(dest.top, dest.bottom - tp.height),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(at.dx - 4, at.dy - 2, tp.width + 8, tp.height + 4),
          const Radius.circular(6),
        ),
        Paint()..color = marker,
      );
      tp.paint(canvas, at);
    }
    for (var i = 0; i < taps.length; i++) {
      final tap = taps[i];
      final o = Offset(dest.left + tap.x * dest.width, dest.top + tap.y * dest.height);
      final color = tap.correct == null ? marker : (tap.correct! ? good : bad);
      canvas.drawCircle(o, 9, Paint()..color = color.withValues(alpha: 0.85));
      _text(canvas, '${i + 1}', o, markerOn, 10);
    }
  }

  @override
  bool shouldRepaint(_IdentificationPainter old) =>
      old.image != image ||
      old.coverColours != coverColours ||
      old.src != src ||
      old.dest != dest ||
      old.taps != taps ||
      old.plan.answerRegions.length != plan.answerRegions.length ||
      old.plan.markers.length != plan.markers.length;
}

extension on Color {
  Color darken(double amount) => Color.lerp(this, const Color(0xFF000000), amount)!;
  Color lighten(double amount) => Color.lerp(this, const Color(0xFFFFFFFF), amount)!;
}
