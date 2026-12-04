import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/design.dart';
import '../../core/ai/ai_gateway_client.dart';
import '../editor/providers.dart';
import '../settings/entitlements.dart';
import '../settings/premium_plan_sheet.dart';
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

  /// Checks the allowance before showing anything.
  ///
  /// Up front, not after the user has picked a size and sat through text
  /// extraction: being told you are out of allowance only once the work is
  /// done is the version of this that makes people cross.
  static Future<void> open(
    BuildContext context, {
    required String documentId,
    required String title,
    required int pageCount,
  }) async {
    final container = ProviderScope.containerOf(context);
    final ent = await container.read(entitlementProvider.future);
    if (!context.mounted) return;

    if (!ent.canGenerateFlashcardDeck) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Deck limit reached'),
          content: Text(
            '${ent.flashcardUsageLabel()}.\n\n'
            'Premium generates as many decks as you like. Decks you already '
            'have stay yours to study either way.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                PremiumPlanSheet.show(context);
              },
              child: const Text('See Premium'),
            ),
          ],
        ),
      );
      return;
    }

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
  double _progress = 0;
  String _status = '';
  String _error = '';

  Future<void> _generate() async {
    setState(() {
      _phase = _Phase.working;
      _progress = 0.05;
      _status = 'Reading your document…';
    });

    try {
      final service = ref.read(documentTextServiceProvider);
      await service.index(
        widget.documentId,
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

      final extracted = await service.pageTexts(widget.documentId);
      final pages = <SourcePage>[
        // pageIndex is 0-based; a card citing "page 1" has to mean the first
        // page, not the second.
        for (final p in extracted) (page: p.pageIndex + 1, text: p.text),
      ];

      final deckId = await ref.read(flashcardGeneratorProvider).run(
            pages: pages,
            count: _size,
            title: widget.title,
            documentId: widget.documentId,
            sourceLabel: '${widget.pageCount} '
                '${widget.pageCount == 1 ? 'page' : 'pages'}',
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
    return Scaffold(
      backgroundColor: t.canvas,
      appBar: AppBar(
        title: const Text('Make flashcards'),
        backgroundColor: t.canvas,
        surfaceTintColor: Colors.transparent,
      ),
      body: switch (_phase) {
        _Phase.setup => _Setup(
            title: widget.title,
            pageCount: widget.pageCount,
            size: _size,
            onSize: (v) => setState(() => _size = v),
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
    required this.title,
    required this.pageCount,
    required this.size,
    required this.onSize,
    required this.onGenerate,
  });

  final String title;
  final int pageCount;
  final int size;
  final ValueChanged<int> onSize;
  final VoidCallback onGenerate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final ent = ref.watch(entitlementProvider).asData?.value;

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
              const SizedBox(height: 26),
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
              const SizedBox(height: 18),
              Text(
                'Cards are written only from what this document says. Review '
                'them before you trust them — anything generated can be '
                'wrong, and a wrong card is one you will memorise.',
                style: TextStyle(fontSize: 12.5, height: 1.5, color: t.textMuted),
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
                if (ent != null && !ent.isPremium) ...[
                  Text(
                    ent.flashcardUsageLabel(),
                    style: AppTokens.mono(size: 11, color: t.textFaint),
                  ),
                  const SizedBox(height: 10),
                ],
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: onGenerate,
                    style: FilledButton.styleFrom(
                      backgroundColor: t.accent,
                      foregroundColor: t.accentText,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                    ),
                    child: Text('Generate $size cards'),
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
