import 'dart:js_interop';
import 'dart:ui';

import 'package:web/web.dart' as web;

String? _last;

/// Paints the browser page behind the Flutter canvas in the app's own
/// background colour.
///
/// The page shows through whenever the canvas does not cover it — before the
/// first frame, while the window resizes, when the browser re-creates the
/// canvas — and it was default white, which in dark mode read as the whole
/// app blinking. index.html sets the colour from the saved theme before
/// anything loads; this keeps it in step when the theme changes afterwards.
void setWebBackdrop(Color color) {
  final css = '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
  if (css == _last) return;
  _last = css;
  final root = web.document.documentElement;
  if (root != null && root.isA<web.HTMLElement>()) {
    (root as web.HTMLElement).style.backgroundColor = css;
  }
  web.document.body?.style.backgroundColor = css;
}
