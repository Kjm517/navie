import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/design.dart';
import '../../core/ai/ai_gateway_client.dart';
import '../../core/models/outline_entry.dart';
import '../../core/network/network_status.dart';
import '../editor/providers.dart';
import '../editor/quiz/quiz_models.dart';
import '../editor/quiz/source_picker_sheet.dart';
import '../library/providers.dart';
import '../settings/entitlements.dart';
import '../settings/premium_plan_sheet.dart';
import 'flashcard_decks_page.dart';
import 'flashcard_generator.dart';
import 'flashcards_providers.dart';

/// "Make flashcards" from an open document: pick a size, wait, get a deck.
///
/// A screen rather than a sheet because generation takes long enough that the
/// user will background the app, and a sheet dismissed by a stray tap would
/// throw away work already paid for.
class FlashcardFlow extends ConsumerStatefulWidget {
  const FlashcardFlow({
    super.key,
    required this.documentId,
    required this.title,
    required this.pageCount,
  });

  final String documentId;
  final String title;
  final int pageCount;

  /// Opens the screen whatever the allowance or connection.
  ///
  /// It also holds this document's deck history, so it must open for someone
  /// who is out of allowance or offline: those are the people whose decks
  /// already exist. The limit is still shown before any work starts — the
  /// Generate button says so — which is what used to need a dialog here.
  static Future<void> open(
    BuildContext context, {
    required String documentId,
    required String title,
    required int pageCount,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => FlashcardFlow(
          documentId: documentId,
          title: title,
          pageCount: pageCount,
        ),
      ),
    );
  }

  @override
  ConsumerState<FlashcardFlow> createState() => _FlashcardFlowState();
}

enum _Phase { setup, working, failed }

class _FlashcardFlowState extends ConsumerState<FlashcardFlow> {
  _Phase _phase = _Phase.setup;
  int _size = kDeckSizes[1].count;
  bool _problemSolving = false;
  QuizSource _source = const QuizSource();
  double _progress = 0;
  String _status = '';
  String _error = '';

  /// Most pages one generation will extract. The prompt only holds
  /// [kMaxPromptChars] of text anyway, so reading 900 pages to use 10 of them
  /// was minutes of extraction for nothing.
  static const _kPageCap = 60;

  @override
  void initState() {
    super.initState();
    // The outline is what the section picker lists; build it in the
    // background so it is usually ready by the time someone taps Source.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        ref.read(documentTextServiceProvider).ensureOutline(widget.documentId),
      );
    });
  }

  List<OutlineNode> get _outline {
    final json = ref
        .read(documentStreamProvider(widget.documentId))
        .asData
        ?.value
        ?.outline;
    return OutlineNode.nest(OutlineEntry.decode(json));
  }

  Future<void> _pickSource() async {
    final next = await showModalBottomSheet<QuizSource>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SourcePickerSheet(
        pageCount: widget.pageCount,
        outline: _outline,
        initial: _source,
      ),
    );
    if (next == null || !mounted) return;
    setState(() => _source = next);
  }

  Future<void> _generate() async {
    final outline = _outline;
    final chosen =
        _source.pageFilter(outline: outline, pageCount: widget.pageCount) ??
        {for (var i = 0; i < widget.pageCount; i++) i};
    if (chosen.isEmpty) {
      _fail('No pages selected. Pick a chapter or a page range.');
      return;
    }
    final pageIndices = samplePageIndices(chosen, _kPageCap);
    final sourceLabel = _source.label(
      outline: outline,
      pageCount: widget.pageCount,
    );

    setState(() {
      _phase = _Phase.working;
      _progress = 0.05;
      _status = 'Reading your document…';
    });

    try {
      final service = ref.read(documentTextServiceProvider);
      await service.index(
        widget.documentId,
        pageIndices: pageIndices,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _progress = 0.05 + p * 0.45;
            _status = 'Extracting text…';
          });
        },
      );
      if (!mounted) return;

      setState(() {
        _progress = 0.55;
        _status = 'Writing cards…';
      });

      // Formula cards need the text with its case: the search index is
      // lower-cased, which turns "D = 2d" into "d = 2d" and "MW" into "mw".
      final extracted = _problemSolving
          ? await service.pageTextsWithCase(
              widget.documentId,
              pageIndices,
            )
          : await service.pageTexts(widget.documentId);
      final pages = <SourcePage>[
        // pageIndex is 0-based; a card citing "page 1" has to mean the first
        // page, not the second.
        for (final p in extracted)
          if (pageIndices.contains(p.pageIndex))
            (page: p.pageIndex + 1, text: p.text),
      ];

      final deckId = await ref
          .read(flashcardGeneratorProvider)
          .run(
            pages: pages,
            count: _size,
            title: _deckTitle(outline),
            documentId: widget.documentId,
            sourceLabel: sourceLabel,
            problemSolving: _problemSolving,
          );
      if (!mounted) return;

      // Refresh the allowance — this generation just consumed one.
      ref.invalidate(entitlementProvider);
      ref.invalidate(deckSummariesProvider);

      Navigator.of(context).pop();
      context.push('/flashcards/$deckId');
    } on AiGatewayException catch (e) {
      _fail(e.message);
    } on StateError catch (e) {
      _fail(e.message);
    } catch (e) {
      _fail('$e');
    }
  }

  /// A deck from one chapter is named after the chapter: the history lists
  /// several decks per book, and five rows all titled after the book could
  /// not be told apart.
  String _deckTitle(List<OutlineNode> outline) {
    if (_source.mode == QuizSourceMode.sections) {
      // The picker stores a checked chapter with all its subsections; those
      // are represented by the chapter, so only the topmost selected ids
      // count towards "one section".
      final ids = _source.sectionIds;
      final top = [
        for (final id in ids)
          if (!OutlineNode.ancestorIds(id).any(ids.contains)) id,
      ];
      if (top.length == 1) {
        final node = OutlineNode.find(outline, top.single);
        if (node != null && node.title.trim().isNotEmpty) return node.title;
      }
    }
    return widget.title;
  }

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _phase = _Phase.failed;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    // Rebuild when the outline lands, so the source label stops reading
    // "No sections selected" against an outline that is now there.
    ref.watch(documentStreamProvider(widget.documentId));
    return Scaffold(
      backgroundColor: t.canvas,
      appBar: AppBar(
        title: const Text('Make flashcards'),
        backgroundColor: t.canvas,
        surfaceTintColor: Colors.transparent,
      ),
      body: switch (_phase) {
        _Phase.setup => _Setup(
          documentId: widget.documentId,
          title: widget.title,
          pageCount: widget.pageCount,
          sourceLabel: _source.label(
            outline: _outline,
            pageCount: widget.pageCount,
          ),
          onPickSource: _pickSource,
          size: _size,
          onSize: (v) => setState(() => _size = v),
          problemSolving: _problemSolving,
          onProblemSolving: (v) => setState(() => _problemSolving = v),
          onGenerate: _generate,
        ),
        _Phase.working => _Working(progress: _progress, status: _status),
        _Phase.failed => _Failed(
          message: _error,
          onRetry: () => setState(() => _phase = _Phase.setup),
        ),
      },
    );
  }
}

class _Setup extends ConsumerWidget {
  const _Setup({
    required this.documentId,
    required this.title,
    required this.pageCount,
    required this.sourceLabel,
    required this.onPickSource,
    required this.size,
    required this.onSize,
    required this.problemSolving,
    required this.onProblemSolving,
    required this.onGenerate,
  });

  final String documentId;
  final String title;
  final int pageCount;
  final String sourceLabel;
  final VoidCallback onPickSource;
  final int size;
  final ValueChanged<int> onSize;
  final bool problemSolving;
  final ValueChanged<bool> onProblemSolving;
  final VoidCallback onGenerate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final ent = ref.watch(entitlementProvider).asData?.value;
    final history =
        ref.watch(documentDeckSummariesProvider(documentId)).asData?.value ??
        const <DeckSummary>[];
    final online = ref.watch(onlineProvider).asData?.value ?? true;
    // Unknown entitlement (still loading, or offline with nothing cached)
    // does not block: the allowance is a nudge, and a spinner on the button
    // forever is worse than letting one extra request through.
    final limited = ent != null && !ent.canGenerateFlashcardDeck;

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            children: [
              Text('FROM', style: AppTokens.sectionLabel(t.textFaint)),
              const SizedBox(height: 8),
              Text(
                title,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '$pageCount ${pageCount == 1 ? 'page' : 'pages'}',
                style: AppTokens.mono(size: 11.5, color: t.textMuted),
              ),
              if (history.isNotEmpty) ...[
                const SizedBox(height: 26),
                Text(
                  'YOUR DECKS FROM THIS DOCUMENT · ${history.length}',
                  style: AppTokens.sectionLabel(t.textFaint),
                ),
                const SizedBox(height: 10),
                for (final summary in history)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: DeckTile(summary: summary),
                  ),
              ],
              const SizedBox(height: 26),
              Text(
                history.isEmpty ? 'MAKE CARDS FROM' : 'NEW DECK FROM',
                style: AppTokens.sectionLabel(t.textFaint),
              ),
              const SizedBox(height: 10),
              Material(
                color: t.surface,
                borderRadius: BorderRadius.circular(Radii.control),
                child: InkWell(
                  borderRadius: BorderRadius.circular(Radii.control),
                  onTap: onPickSource,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
                    child: Row(
                      children: [
                        Icon(Icons.menu_book_rounded, color: t.textMuted),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Source pages',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                sourceLabel,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: t.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, color: t.textFaint),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 22),
              Text('DECK SIZE', style: AppTokens.sectionLabel(t.textFaint)),
              const SizedBox(height: 10),
              for (final option in kDeckSizes)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _SizeOption(
                    option: option,
                    selected: option.count == size,
                    onTap: () => onSize(option.count),
                  ),
                ),
              const SizedBox(height: 14),
              Material(
                color: t.surface,
                borderRadius: BorderRadius.circular(Radii.control),
                child: SwitchListTile(
                  value: problemSolving,
                  onChanged: onProblemSolving,
                  activeThumbColor: t.accent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.control),
                  ),
                  title: Text(
                    'Formulas & problem solving',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                  subtitle: Text(
                    'Adds formula cards and practice problems with worked '
                    'solutions',
                    style: TextStyle(fontSize: 12.5, color: t.textMuted),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Text(
                'Cards are written only from what this document says. Review '
                'them before you trust them — anything generated can be '
                'wrong, and a wrong card is one you will memorise.',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.5,
                  color: t.textMuted,
                ),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
            child: Column(
              children: [
                if (!online) ...[
                  Text(
                    'Offline — your decks above still work. Generating a new '
                    'one needs a connection.',
                    textAlign: TextAlign.center,
                    style: AppTokens.mono(size: 11, color: t.textFaint),
                  ),
                  const SizedBox(height: 10),
                ] else if (ent != null && !ent.isPremium) ...[
                  Text(
                    limited
                        ? '${ent.flashcardUsageLabel()} — decks you have stay '
                              'yours to study'
                        : ent.flashcardUsageLabel(),
                    textAlign: TextAlign.center,
                    style: AppTokens.mono(size: 11, color: t.textFaint),
                  ),
                  const SizedBox(height: 10),
                ],
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: !online
                        ? null
                        : limited
                        ? () => PremiumPlanSheet.show(context)
                        : onGenerate,
                    style: FilledButton.styleFrom(
                      backgroundColor: t.accent,
                      foregroundColor: t.accentText,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                    ),
                    child: Text(
                      limited
                          ? 'See Premium for more decks'
                          : 'Generate $size cards',
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SizeOption extends StatelessWidget {
  const _SizeOption({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final ({int count, String label, String hint}) option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Material(
      color: selected ? t.accentSoft : t.surface,
      borderRadius: BorderRadius.circular(Radii.control),
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      option.label,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: selected ? t.accentText : t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'about ${option.hint}',
                      style: TextStyle(fontSize: 12.5, color: t.textMuted),
                    ),
                  ],
                ),
              ),
              Text(
                '${option.count}',
                style: AppTokens.mono(
                  size: 14,
                  weight: FontWeight.w700,
                  color: selected ? t.accentText : t.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Working extends StatelessWidget {
  const _Working({required this.progress, required this.status});

  final double progress;
  final String status;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 44),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 180,
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 4,
                backgroundColor: t.fill,
                valueColor: AlwaysStoppedAnimation(t.accent),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              status,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: t.textSecondary),
            ),
            const SizedBox(height: 8),
            Text(
              'This can take a minute on a long document.',
              textAlign: TextAlign.center,
              style: AppTokens.mono(size: 11, color: t.textFaint),
            ),
          ],
        ),
      ),
    );
  }
}

class _Failed extends StatelessWidget {
  const _Failed({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 36),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded, size: 42, color: t.textFaint),
            const SizedBox(height: 16),
            Text(
              'Could not make a deck',
              style: TextStyle(
                fontSize: 16.5,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.5, color: t.textMuted),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Close'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: onRetry,
                  style: FilledButton.styleFrom(
                    backgroundColor: t.accent,
                    foregroundColor: t.accentText,
                  ),
                  child: const Text('Try again'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
