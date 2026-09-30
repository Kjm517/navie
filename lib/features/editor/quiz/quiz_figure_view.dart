import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/design.dart';
import '../../../core/db/database.dart';
import '../providers.dart';
import 'marker_colour.dart';
import 'quiz_models.dart';

/// The diagram an identification item is asking about, with the marker drawn
/// on it.
///
/// Unlike [QuizSourcePreview] this is inline and shown *before* the answer:
/// the figure is the question. It also crops to the marked area rather than
/// showing the whole page — a full textbook page scaled into a card leaves the
/// structure a few pixels wide, which is not something a student can name.
class QuizFigureView extends ConsumerStatefulWidget {
  const QuizFigureView({
    super.key,
    required this.documentId,
    required this.question,
    this.height = 260,
  });

  final String documentId;
  final QuizQuestion question;
  final double height;

  @override
  ConsumerState<QuizFigureView> createState() => _QuizFigureViewState();
}

class _QuizFigureViewState extends ConsumerState<QuizFigureView> {
  ui.Image? _image;
  bool _loading = true;
  Color _arrow = const Color(kMarkerRed);
  MarkerApproach _approach = MarkerApproach.right;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void didUpdateWidget(QuizFigureView old) {
    super.didUpdateWidget(old);
    if (old.question.pageIndex != widget.question.pageIndex ||
        old.question.figure?.region.w != widget.question.figure?.region.w) {
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final pages =
        await ref.read(pageRepositoryProvider).getPages(widget.documentId);
    NotePage? page;
    for (final row in pages) {
      if (row.pageIndex == widget.question.pageIndex) {
        page = row;
        break;
      }
    }
    if (!mounted) return;
    if (page == null) {
      setState(() => _loading = false);
      return;
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final width = MediaQuery.sizeOf(context).width;
    // Resolution has to scale with the crop, not sit at a fixed multiplier.
    // Showing a fifth of the page from a 1.6x render leaves roughly a third of
    // the pixels the card actually paints, which is why the figure looked
    // soft. Ask for what the visible slice needs, then cap it: a page is
    // decoded into memory, and on web that memory is the whole ceiling.
    final slice = widget.question.figure?.region.w ??
        widget.question.highlight?.w ??
        1.0;
    final zoom = (1 / slice.clamp(0.05, 1.0)).clamp(1.0, 6.0);
    final target = (width * dpr * zoom).clamp(900.0, 3600.0);
    final image = await ref
        .read(pageBackgroundServiceProvider)
        .loadThumbnail(page, targetWidth: target);
    if (!mounted) {
      image?.dispose();
      return;
    }
    setState(() {
      _image?.dispose();
      _image = image;
      _loading = false;
    });

    // After the figure is on screen, not before: the colour only refines what
    // is already visible, and a student should not wait on a second decode to
    // see the plate.
    final marked = widget.question.figure?.target ??
        widget.question.highlight?.asStructureMarker();
    if (image == null || marked == null) return;
    final plan = await markerPlanOnPage(image, marked);
    if (!mounted) return;
    setState(() {
      _arrow = Color(plan.colour);
      _approach = plan.approach;
    });
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  /// The painter, shared by the card and the full-screen viewer so a student
  /// zooms into the same marked figure rather than a different rendering of
  /// the page.
  QuizFigurePainter _painter(AppTokens t, ui.Image image) => QuizFigurePainter(
        image: image,
        figure: widget.question.figure,
        spot: widget.question.highlight,
        marker: t.premium,
        markerOn: t.premiumOn,
        coverColor: t.surface,
        coverLine: t.line,
        arrowColor: _arrow,
        approach: _approach,
      );

  /// Opens the figure full screen, where it can be pinched and dragged.
  ///
  /// The card is 240px tall on a phone and a plate is a whole page: the
  /// marked structure can be a few pixels across, which is not something
  /// anyone can name. The page is already rendered at up to 3600px for this
  /// reason, so zooming has real detail to show rather than a magnified blur.
  void _openFullScreen(ui.Image image) {
    final t = context.tokens;
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: Colors.black87,
        pageBuilder: (context, _, _) => QuizFigureZoomPage(
          painter: _painter(t, image),
          prompt: widget.question.prompt,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final image = _image;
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
          : image == null
              ? Center(
                  child: Text(
                    'Figure unavailable',
                    style: TextStyle(color: t.textMuted),
                  ),
                )
              : Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _painter(t, image),
                        size: Size.infinite,
                      ),
                    ),
                    // The whole figure is the target: a student reaching for a
                    // detail taps the detail, not a button in the corner.
                    Positioned.fill(
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => _openFullScreen(image),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: t.surface.withValues(alpha: 0.88),
                            borderRadius: BorderRadius.circular(Radii.inner),
                            border: Border.all(color: t.line),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.zoom_in_rounded,
                                size: 15,
                                color: t.textSecondary,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                'Tap to zoom',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}

/// The figure on its own, pinchable.
///
/// Public for the same reason the painter is: whether the zoom actually
/// reaches far enough to read a label is a question about this widget, not
/// about the card that opens it.
class QuizFigureZoomPage extends StatelessWidget {
  const QuizFigureZoomPage({
    super.key,
    required this.painter,
    required this.prompt,
  });

  final QuizFigurePainter painter;
  final String prompt;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 8, 8),
                    child: Text(
                      prompt,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            Expanded(
              child: InteractiveViewer(
                // Deep enough to read a label on a full-page plate, and the
                // painter draws into the transformed canvas, so this is real
                // resolution rather than a magnified screenshot.
                maxScale: 8,
                minScale: 1,
                child: CustomPaint(painter: painter, size: Size.infinite),
              ),
            ),
            const Padding(
              padding: EdgeInsets.only(bottom: 10, top: 4),
              child: Text(
                'Pinch or scroll to zoom · drag to move',
                style: TextStyle(color: Colors.white54, fontSize: 11.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Draws the page zoomed to the marked structure, with a ring around it.
///
/// Public so a test can paint it and read the pixels back: whether a callout
/// number is still legible under its ring, or a key is really hidden, is not
/// something the surrounding widget can answer.
class QuizFigurePainter extends CustomPainter {
  QuizFigurePainter({
    required this.image,
    required this.figure,
    required this.spot,
    required this.marker,
    required this.markerOn,
    required this.coverColor,
    required this.coverLine,
    this.arrowColor = const Color(0xFFD32F2F),
    this.approach = MarkerApproach.right,
  });

  final ui.Image image;

  /// Set for a blanked diagram: crop to it, cover every label, number them.
  final QuizFigure? figure;

  /// Used when there is no [figure] — a model-written item marks a structure.
  final QuizHighlight? spot;

  final Color marker;
  final Color markerOn;
  final Color coverColor;
  final Color coverLine;

  /// Colour of the arrow, chosen against the pixels it will sit on.
  final Color arrowColor;

  /// Which side it flies in from — the emptiest one, so it is never taken for
  /// a leader line belonging to the plate.
  final MarkerApproach approach;

  @override
  void paint(Canvas canvas, Size size) {
    final iw = image.width.toDouble();
    final ih = image.height.toDouble();

    final diagram = figure;
    if (diagram != null) {
      _paintBlankedFigure(canvas, size, diagram, iw, ih);
      return;
    }

    final hl = spot?.asStructureMarker();

    // Without a marker there is nothing to zoom to, so show the whole page.
    if (hl == null) {
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, iw, ih),
        _fit(Rect.fromLTWH(0, 0, iw, ih), size),
        Paint()..filterQuality = FilterQuality.medium,
      );
      return;
    }

    // Context around the structure: enough of the figure to orient by, not so
    // much that the marked part shrinks away again.
    final cx = (hl.x + hl.w / 2) * iw;
    final cy = (hl.y + hl.h / 2) * ih;
    final span = (hl.w * iw).clamp(1.0, iw) * 5.0;
    final spanY = (hl.h * ih).clamp(1.0, ih) * 5.0;
    final half = (span > spanY ? span : spanY) / 2;

    var src = Rect.fromCenter(
      center: Offset(cx, cy),
      width: half * 2,
      height: half * 2 * (size.height / size.width),
    );
    // Keep the crop on the page.
    src = _shiftInside(src, Rect.fromLTWH(0, 0, iw, ih));

    canvas.drawImageRect(
      image,
      src,
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..filterQuality = FilterQuality.medium,
    );

    // The ring, mapped from page space into the cropped view.
    final sx = size.width / src.width;
    final sy = size.height / src.height;
    final target = Rect.fromLTWH(
      (hl.x * iw - src.left) * sx,
      (hl.y * ih - src.top) * sy,
      hl.w * iw * sx,
      hl.h * ih * sy,
    ).inflate(6);

    // Nothing is covered on this path: it draws a model-written item, where
    // the marker is the structure being asked about. Painting over it would
    // hide the very thing the student has to name — so it is pointed at
    // instead, the way a textbook's own leader lines do it.
    //
    // Unless it fell off the page: the crop is shifted to stay on the sheet,
    // so a marker in the outer margin ends up outside the view, and an arrow
    // drawn to it points into empty card.
    if (Rect.fromLTWH(0, 0, size.width, size.height).contains(target.center)) {
      _paintArrow(canvas, size, target.center);
    }
  }

  /// Points at [tip] from the side with the most empty paper.
  ///
  /// A ring says "somewhere in here" and gets vaguer as the box gets bigger.
  /// This says one place twice over: the head arrives at the structure, and a
  /// filled dot sits on the exact point — on a crowded plate the difference
  /// between the head and the point is two structures.
  void _paintArrow(Canvas canvas, Size size, Offset tip) {
    final (dx, dy) = switch (approach) {
      MarkerApproach.left => (-1.0, 0.0),
      MarkerApproach.right => (1.0, 0.0),
      MarkerApproach.above => (0.0, -1.0),
      MarkerApproach.below => (0.0, 1.0),
    };
    final length = math.min(size.shortestSide * 0.34, 130.0);
    final gap = math.max(9.0, size.shortestSide * 0.035);
    final start = Offset(tip.dx + dx * length, tip.dy + dy * length);
    final end = Offset(tip.dx + dx * gap, tip.dy + dy * gap);

    // An outline under everything, so the marker reads on pale bone and on a
    // dark micrograph alike without having to match either.
    final outline = arrowColor.computeLuminance() > 0.5
        ? const Color(0xAA000000)
        : const Color(0x88FFFFFF);

    void shaft(Color color, double width) {
      canvas.drawLine(
        start,
        end,
        Paint()
          ..color = color
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round,
      );
    }

    shaft(outline, 7.5);
    shaft(arrowColor, 4);

    final head = math.max(12.0, size.shortestSide * 0.05);
    final px = -dy, py = dx;
    final path = Path()
      ..moveTo(end.dx - dx * head * 0.9, end.dy - dy * head * 0.9)
      ..lineTo(
        end.dx + dx * head * 0.25 + px * head * 0.6,
        end.dy + dy * head * 0.25 + py * head * 0.6,
      )
      ..lineTo(
        end.dx + dx * head * 0.25 - px * head * 0.6,
        end.dy + dy * head * 0.25 - py * head * 0.6,
      )
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = outline
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.5
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawPath(path, Paint()..color = arrowColor);

    canvas.drawCircle(tip, 4.5, Paint()..color = outline);
    canvas.drawCircle(tip, 3, Paint()..color = arrowColor);
  }

  /// Draws the figure with every label covered and numbered.
  void _paintBlankedFigure(
    Canvas canvas,
    Size size,
    QuizFigure diagram,
    double iw,
    double ih,
  ) {
    final region = diagram.region;
    var src = Rect.fromLTWH(
      region.x * iw,
      region.y * ih,
      math.max(region.w * iw, 1),
      math.max(region.h * ih, 1),
    );
    src = _shiftInside(src, Rect.fromLTWH(0, 0, iw, ih));

    // Fit rather than fill: stretching a diagram to the card's aspect ratio
    // misshapes the very thing being identified.
    final dst = _fit(Rect.fromLTWH(0, 0, src.width, src.height), size);
    canvas.drawImageRect(
      image,
      src,
      dst,
      Paint()..filterQuality = FilterQuality.medium,
    );

    final sx = dst.width / src.width;
    final sy = dst.height / src.height;
    Rect toView(QuizHighlight box) => Rect.fromLTWH(
          dst.left + (box.x * iw - src.left) * sx,
          dst.top + (box.y * ih - src.top) * sy,
          box.w * iw * sx,
          box.h * ih * sy,
        );

    final ringed = diagram.mark;
    for (var i = 0; i < diagram.erase.length; i++) {
      final box = toView(diagram.erase[i]).inflate(3);
      // With a ringed callout the covers are only there to hide the caption's
      // key, so they carry no numbers and none of them is the target.
      final isTarget = ringed == null && i == diagram.targetIndex;
      final rrect = RRect.fromRectAndRadius(box, const Radius.circular(5));

      // Opaque: a translucent wash leaves the word readable underneath, which
      // is the whole failure this exists to prevent.
      canvas.drawRRect(rrect, Paint()..color = coverColor);
      canvas.drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = isTarget ? 2.5 : 1
          ..color = isTarget ? marker : coverLine,
      );
      if (ringed == null) _paintNumber(canvas, box, i + 1, isTarget);
    }

    if (ringed != null) {
      final at = toView(ringed);
      // A marker outside the crop is a marker pointing at nothing — an arrow
      // hanging in the card's margin, aimed off the plate. Older quizzes hold
      // coordinates from before markers were anchored, and this is the last
      // place that can refuse to draw them.
      if (dst.inflate(2).overlaps(at)) {
        if (diagram.arrow) {
          _paintArrow(canvas, size, at.center);
        } else {
          _paintRing(canvas, at);
        }
      }
    }
  }

  /// Rings a callout number the book printed, without covering it.
  void _paintRing(Canvas canvas, Rect box) {
    final ring = RRect.fromRectAndRadius(
      box.inflate(math.max(5, box.shortestSide * 0.35)),
      const Radius.circular(9),
    );
    // A wash rather than a fill: the digit underneath is the question.
    canvas.drawRRect(ring, Paint()..color = marker.withValues(alpha: 0.16));
    canvas.drawRRect(
      ring,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..color = marker,
    );
  }

  /// The number a student answers against. The asked-about one is filled.
  void _paintNumber(Canvas canvas, Rect box, int number, bool isTarget) {
    const radius = 9.0;
    final centre = Offset(box.left - radius * 0.2, box.center.dy);
    canvas.drawCircle(
      centre,
      radius,
      Paint()..color = isTarget ? marker : coverColor,
    );
    canvas.drawCircle(
      centre,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = isTarget ? marker : coverLine,
    );
    final painter = TextPainter(
      text: TextSpan(
        text: '$number',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: isTarget ? markerOn : coverLine,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      centre - Offset(painter.width / 2, painter.height / 2),
    );
  }

  Rect _fit(Rect src, Size size) {
    final scale = (size.width / src.width) < (size.height / src.height)
        ? size.width / src.width
        : size.height / src.height;
    final w = src.width * scale;
    final h = src.height * scale;
    return Rect.fromLTWH((size.width - w) / 2, (size.height - h) / 2, w, h);
  }

  Rect _shiftInside(Rect r, Rect bounds) {
    var out = r;
    if (out.width > bounds.width) {
      out = Rect.fromLTWH(bounds.left, out.top, bounds.width, out.height);
    }
    if (out.height > bounds.height) {
      out = Rect.fromLTWH(out.left, bounds.top, out.width, bounds.height);
    }
    var dx = 0.0;
    var dy = 0.0;
    if (out.left < bounds.left) dx = bounds.left - out.left;
    if (out.right > bounds.right) dx = bounds.right - out.right;
    if (out.top < bounds.top) dy = bounds.top - out.top;
    if (out.bottom > bounds.bottom) dy = bounds.bottom - out.bottom;
    return out.shift(Offset(dx, dy));
  }

  @override
  bool shouldRepaint(QuizFigurePainter old) =>
      old.arrowColor != arrowColor ||
      old.approach != approach ||
      old.image != image ||
      old.spot != spot ||
      old.figure != figure ||
      old.marker != marker ||
      old.coverColor != coverColor;
}
