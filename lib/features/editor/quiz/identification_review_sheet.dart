import 'package:flutter/material.dart';

import '../../../app/design.dart';
import 'identification_art_service.dart';
import 'identification_view.dart';

/// The self-check every generated diagram passes before it can be asked.
///
/// This app has no teacher to approve a question, so the student does — but
/// without being shown the answers. Both pictures are drawn with their labels
/// hidden: the new diagram with numbered markers only, the book's figure with
/// its printed labels covered. What is being judged is "does this drawing
/// show the same thing as my textbook", which needs no names.
///
/// Diagrams that failed the automatic checks twice are listed as flagged with
/// their reasons and cannot be used. Returns the diagrams the student kept;
/// the quiz backfills the rest from the other selected kinds.
class IdentificationReviewSheet extends StatefulWidget {
  const IdentificationReviewSheet({
    super.key,
    required this.documentId,
    required this.diagrams,
  });

  final String documentId;
  final List<GeneratedDiagram> diagrams;

  static Future<List<GeneratedDiagram>> show(
    BuildContext context, {
    required String documentId,
    required List<GeneratedDiagram> diagrams,
  }) async {
    if (diagrams.isEmpty) return const [];
    final kept = await showModalBottomSheet<List<GeneratedDiagram>>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      showDragHandle: true,
      builder: (_) => IdentificationReviewSheet(
        documentId: documentId,
        diagrams: diagrams,
      ),
    );
    return kept ?? const [];
  }

  @override
  State<IdentificationReviewSheet> createState() =>
      _IdentificationReviewSheetState();
}

class _IdentificationReviewSheetState extends State<IdentificationReviewSheet> {
  /// Index -> accepted. Nothing is accepted by default: an unreviewed diagram
  /// is an unverified one.
  final _accepted = <int, bool>{};
  final _showOriginal = <int>{};

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final usable = [
      for (var i = 0; i < widget.diagrams.length; i++)
        if (!widget.diagrams[i].flagged) i,
    ];
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.9,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Check the new diagrams',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Your pages had too few labelled figures, so these were '
                    'drawn from them. Drawings like these can invent parts. '
                    'Compare each with the page and keep only the ones that '
                    'match. Labels are hidden so nothing is spoiled.',
                    style: TextStyle(color: t.textMuted),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                shrinkWrap: true,
                itemCount: widget.diagrams.length,
                separatorBuilder: (_, _) => const SizedBox(height: 18),
                itemBuilder: (context, i) => _tile(context, i),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop([
                  for (final i in usable)
                    if (_accepted[i] == true) widget.diagrams[i],
                ]),
                child: Text(
                  usable.isEmpty
                      ? 'Continue without them'
                      : 'Continue with ${usable.where((i) => _accepted[i] == true).length} '
                            'of ${usable.length}',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(BuildContext context, int i) {
    final t = context.tokens;
    final diagram = widget.diagrams[i];
    final item = diagram.item!;
    final original = _showOriginal.contains(i);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'A diagram of ${diagram.concept.concept}',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            Text(
              'from p.${diagram.concept.pageIndex + 1}',
              style: AppTokens.mono(size: 11, color: t.textFaint),
            ),
          ],
        ),
        const SizedBox(height: 8),
        IdentificationView(
          documentId: widget.documentId,
          item: item,
          revealed: false,
          height: 240,
          showOriginal: original,
        ),
        if (diagram.reference != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => setState(() {
                original ? _showOriginal.remove(i) : _showOriginal.add(i);
              }),
              icon: Icon(
                original ? Icons.auto_awesome_rounded : Icons.menu_book_rounded,
                size: 16,
              ),
              label: Text(original ? 'Show the new diagram' : 'Compare with the page'),
            ),
          ),
        if (original)
          Text(
            'Printed labels are covered where the PDF has them as text; on a '
            'scanned page they may still show.',
            style: TextStyle(color: t.textMuted, fontSize: 12),
          ),
        const SizedBox(height: 6),
        if (diagram.flagged) ...[
          Text(
            'Flagged — it failed the automatic checks twice and will not be used:',
            style: TextStyle(color: t.textSecondary, fontWeight: FontWeight.w600),
          ),
          for (final issue in item.issues)
            Text('• $issue', style: TextStyle(color: t.textMuted, fontSize: 13)),
        ] else
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: true, label: Text('Matches, use it')),
              ButtonSegment(value: false, label: Text('Discard')),
            ],
            emptySelectionAllowed: true,
            selected: {?_accepted[i]},
            onSelectionChanged: (s) =>
                setState(() => _accepted[i] = s.firstOrNull ?? false),
          ),
      ],
    );
  }
}
