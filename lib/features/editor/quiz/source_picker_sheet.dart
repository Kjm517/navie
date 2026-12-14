import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../app/design.dart';
import '../../../core/models/outline_entry.dart';
import 'quiz_models.dart';

/// Chooses which pages a generator reads: all of them, chapters from the
/// document's outline, or a page range.
///
/// Shared by quizzes and flashcards. A 900-page textbook is one chapter's
/// worth of study at a time, and both generators have a text budget that the
/// front matter alone would otherwise fill.
class SourcePickerSheet extends StatefulWidget {
  const SourcePickerSheet({
    super.key,
    required this.pageCount,
    required this.outline,
    required this.initial,
  });

  final int pageCount;
  final List<OutlineNode> outline;
  final QuizSource initial;

  @override
  State<SourcePickerSheet> createState() => _SourcePickerSheetState();
}

class _SourcePickerSheetState extends State<SourcePickerSheet> {
  late QuizSourceMode _mode;
  late Set<String> _sectionIds;
  late int _start;
  late int _end;
  final _expanded = <String>{};

  @override
  void initState() {
    super.initState();
    _mode = widget.initial.mode;
    _sectionIds = OutlineNode.expandSelection(
      widget.initial.sectionIds,
      roots: widget.outline,
    );
    _start = widget.initial.startPage ?? 0;
    _end = widget.initial.endPage ?? math.max(0, widget.pageCount - 1);
    for (final root in widget.outline) {
      _expanded.add(root.id);
    }
    if (widget.outline.isEmpty && _mode == QuizSourceMode.sections) {
      _mode = QuizSourceMode.all;
    }
  }

  QuizSource _current() => switch (_mode) {
    QuizSourceMode.all => const QuizSource(),
    QuizSourceMode.sections => QuizSource(
      mode: QuizSourceMode.sections,
      sectionIds: _sectionIds,
    ),
    QuizSourceMode.pageRange => QuizSource(
      mode: QuizSourceMode.pageRange,
      startPage: math.min(_start, _end),
      endPage: math.max(_start, _end),
    ),
  };

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final height = MediaQuery.sizeOf(context).height * 0.72;
    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Source pages',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: t.text,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, _current()),
                  child: const Text('Done'),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
              children: [
                _modeTile(
                  context,
                  mode: QuizSourceMode.all,
                  title: 'All pages',
                  subtitle: '${widget.pageCount} in this document',
                ),
                if (widget.outline.isNotEmpty)
                  _modeTile(
                    context,
                    mode: QuizSourceMode.sections,
                    title: 'Chapters and sections',
                    subtitle: 'Use the document table of contents',
                  ),
                _modeTile(
                  context,
                  mode: QuizSourceMode.pageRange,
                  title: 'Page range',
                  subtitle: widget.pageCount == 0
                      ? 'No pages'
                      : 'Pages ${_start + 1}–${_end + 1}',
                ),
                if (_mode == QuizSourceMode.pageRange &&
                    widget.pageCount > 1) ...[
                  const SizedBox(height: 8),
                  Text('FROM', style: AppTokens.sectionLabel(t.textFaint)),
                  Slider(
                    value: _start.toDouble(),
                    min: 0,
                    max: (widget.pageCount - 1).toDouble(),
                    divisions: widget.pageCount - 1,
                    label: '${_start + 1}',
                    onChanged: (v) => setState(() {
                      _start = v.round();
                      if (_end < _start) _end = _start;
                    }),
                  ),
                  Text('TO', style: AppTokens.sectionLabel(t.textFaint)),
                  Slider(
                    value: _end.toDouble(),
                    min: 0,
                    max: (widget.pageCount - 1).toDouble(),
                    divisions: widget.pageCount - 1,
                    label: '${_end + 1}',
                    onChanged: (v) => setState(() {
                      _end = v.round();
                      if (_start > _end) _start = _end;
                    }),
                  ),
                ],
                if (_mode == QuizSourceMode.sections &&
                    widget.outline.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('SECTIONS', style: AppTokens.sectionLabel(t.textFaint)),
                  const SizedBox(height: 6),
                  for (final node in widget.outline) _sectionRow(node),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _modeTile(
    BuildContext context, {
    required QuizSourceMode mode,
    required String title,
    required String subtitle,
  }) {
    final t = context.tokens;
    final selected = _mode == mode;
    return ListTile(
      leading: Icon(
        selected
            ? Icons.radio_button_checked_rounded
            : Icons.radio_button_off_rounded,
        color: selected ? t.premiumText : t.textMuted,
      ),
      title: Text(title),
      subtitle: Text(subtitle),
      onTap: () => setState(() => _mode = mode),
    );
  }

  Widget _sectionRow(OutlineNode node) {
    final t = context.tokens;
    final subtree = node.subtreeIds;
    final selectedCount = subtree.where(_sectionIds.contains).length;
    final checked = selectedCount == subtree.length;
    final partial = selectedCount > 0 && !checked;
    final open = _expanded.contains(node.id);
    final indent = 8.0 + node.depth.clamp(0, 5) * 14.0;
    return Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.fromLTRB(indent, 0, 8, 0),
          leading: Icon(
            checked
                ? Icons.check_box_rounded
                : partial
                ? Icons.indeterminate_check_box_rounded
                : Icons.check_box_outline_blank_rounded,
            color: checked || partial ? t.premiumText : t.textMuted,
          ),
          title: Text(node.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            'p.${node.pageNumber}',
            style: AppTokens.mono(size: 11, color: t.textFaint),
          ),
          trailing: node.hasChildren
              ? IconButton(
                  tooltip: open ? 'Collapse' : 'Expand',
                  onPressed: () => setState(() {
                    if (!_expanded.add(node.id)) _expanded.remove(node.id);
                  }),
                  icon: Icon(
                    open
                        ? Icons.expand_more_rounded
                        : Icons.chevron_right_rounded,
                    color: t.textMuted,
                  ),
                )
              : null,
          onTap: () => setState(() {
            _sectionIds = OutlineNode.toggleSubtree(_sectionIds, node);
          }),
        ),
        if (open)
          for (final child in node.children) _sectionRow(child),
      ],
    );
  }
}
