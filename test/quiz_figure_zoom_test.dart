import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/editor/quiz/quiz_figure_view.dart';
import 'package:notably/features/editor/quiz/quiz_models.dart';

/// A card is 240px tall on a phone and a plate is a whole page, so the marked
/// structure can be a few pixels across. The zoom is what makes those
/// questions answerable at all.
Future<ui.Image> blankPage() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, 200, 200),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  return recorder.endRecording().toImage(200, 200);
}

void main() {
  testWidgets('opens on the figure, zoomable and dismissable', (tester) async {
    final image = await blankPage();
    addTearDown(image.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: QuizFigureZoomPage(
          prompt: 'What is the marked structure?',
          painter: QuizFigurePainter(
            image: image,
            figure: null,
            spot: const QuizHighlight(x: 0.3, y: 0.3, w: 0.05, h: 0.05),
            marker: const Color(0xFFE0B341),
            markerOn: const Color(0xFF1A1A1A),
            coverColor: const Color(0xFFFFFFFF),
            coverLine: const Color(0xFFDDDDDD),
          ),
        ),
      ),
    );

    expect(find.text('What is the marked structure?'), findsOneWidget);

    final viewer = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer),
    );
    // Deep enough to read a label on a full-page plate.
    expect(viewer.maxScale, greaterThanOrEqualTo(6));
    // And no zooming out past the figure, which would strand it in a corner.
    expect(viewer.minScale, 1);

    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
  });
}
