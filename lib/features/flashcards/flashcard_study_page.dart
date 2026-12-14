import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/design.dart';
import '../../core/db/database.dart';
import '../editor/quiz/quiz_models.dart';
import '../editor/quiz/quiz_source_preview.dart';
import 'flashcards_providers.dart';
import 'flashcards_repository.dart';
import 'srs.dart';

/// One study sitting: the queue built when the screen opened, answered card
/// by card.
///
/// The queue is fixed at entry. Rebuilding it as answers land would mean a
/// card graded "Again" — which becomes due immediately — reappears at an
/// unpredictable position mid-session, and the progress bar would walk
/// backwards. Failed cards are instead re-queued explicitly, at the end.
class FlashcardStudyPage extends ConsumerStatefulWidget {
  const FlashcardStudyPage({
    super.key,
    required this.deckId,
    required this.deckTitle,
    this.documentId,
  });

  final String deckId;
  final String deckTitle;

  /// The document the deck was generated from, for "Reference". Null for a
  /// hand-made deck, or once the source has been deleted (the deck outlives
  /// it by design), and then there is nothing to show.
  final String? documentId;

  @override
  ConsumerState<FlashcardStudyPage> createState() => _FlashcardStudyPageState();
}

class _FlashcardStudyPageState extends ConsumerState<FlashcardStudyPage> {
  final List<Flashcard> _queue = [];
  bool _loaded = false;
  int _index = 0;
  bool _revealed = false;
  int _answered = 0;
  int _again = 0;

  /// A grade is being written. Two quick taps used to record the same card
  /// twice and advance twice, skipping the card after it.
  bool _grading = false;

  /// Cards seen in this sitting, so the summary can say something true about
  /// it rather than about the deck.
  final Set<String> _seen = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cards = await ref
        .read(flashcardsRepositoryProvider)
        .cardsIn(widget.deckId);
    if (!mounted) return;
    setState(() {
      _queue
        ..clear()
        ..addAll(buildSession(cards, stateOf: srsStateOf, now: DateTime.now()));
      _loaded = true;
    });
  }

  Flashcard? get _current => _index < _queue.length ? _queue[_index] : null;

  Future<void> _grade(ReviewGrade grade) async {
    final card = _current;
    if (card == null || _grading) return;
    setState(() => _grading = true);

    final Flashcard saved;
    try {
      saved = await ref
          .read(flashcardsRepositoryProvider)
          .recordReview(card, grade);
    } catch (e) {
      // Not advanced: the card is still on screen to grade again.
      if (mounted) {
        setState(() => _grading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save that answer: $e')),
        );
      }
      return;
    }
    if (!mounted) return;

    setState(() {
      _grading = false;
      _seen.add(card.id);
      _answered++;
      if (grade == ReviewGrade.again) {
        _again++;
        // Back to the end of this sitting, not to tomorrow: the correction
        // is only useful while it is fresh. The *saved* card, so its second
        // answer schedules from the lapse just recorded.
        _queue.add(saved);
      }
      _index++;
      _revealed = false;
    });

    // The deck list's due counts are now stale.
    ref.invalidate(deckSummariesProvider);
  }

  /// Opens the cited page, highlighting the answer where it can be found —
  /// the same preview quizzes use for "See page".
  void _openReference(Flashcard card) {
    final documentId = widget.documentId;
    final page = card.sourcePage;
    if (documentId == null || page == null) return;
    final pageIndex = page - 1;
    QuizSourcePreview.show(
      context,
      documentId: documentId,
      pageIndex: pageIndex,
      target: QuizSourceTarget(
        answer: card.back,
        prompt: card.front,
        sourcePageIndex: pageIndex,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final card = _current;

    return Scaffold(
      backgroundColor: t.canvas,
      appBar: AppBar(
        title: Text(widget.deckTitle),
        backgroundColor: t.canvas,
        surfaceTintColor: Colors.transparent,
        bottom: _loaded && _queue.isNotEmpty
            ? PreferredSize(
                preferredSize: const Size.fromHeight(3),
                child: LinearProgressIndicator(
                  value: _queue.isEmpty ? 0 : _index / _queue.length,
                  minHeight: 3,
                  backgroundColor: t.fill,
                  valueColor: AlwaysStoppedAnimation(t.accent),
                ),
              )
            : null,
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : card == null
          ? _Done(answered: _answered, again: _again, seen: _seen.length)
          : _CardView(
              card: card,
              revealed: _revealed,
              position: _index + 1,
              total: _queue.length,
              onReveal: () => setState(() => _revealed = true),
              onGrade: _grading ? null : _grade,
              onReference: widget.documentId == null || card.sourcePage == null
                  ? null
                  : () => _openReference(card),
            ),
    );
  }
}

class _CardView extends StatelessWidget {
  const _CardView({
    required this.card,
    required this.revealed,
    required this.position,
    required this.total,
    required this.onReveal,
    required this.onGrade,
    this.onReference,
  });

  final Flashcard card;
  final bool revealed;
  final int position;
  final int total;
  final VoidCallback onReveal;

  /// Shows the source page; null when the card cites none or the deck has
  /// no document to open.
  final VoidCallback? onReference;

  /// Null while an answer is being saved, which disables the grade buttons.
  final void Function(ReviewGrade)? onGrade;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;

    return Column(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: revealed ? null : onReveal,
            behavior: HitTestBehavior.opaque,
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '$position / $total',
                      style: AppTokens.mono(size: 11.5, color: t.textFaint),
                    ),
                    const SizedBox(height: 28),
                    Text(
                      card.front,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 22,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    if (!revealed && card.hint != null) ...[
                      const SizedBox(height: 18),
                      Text(
                        card.hint!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14,
                          fontStyle: FontStyle.italic,
                          color: t.textMuted,
                        ),
                      ),
                    ],
                    if (revealed) ...[
                      const SizedBox(height: 22),
                      Container(height: 1, width: 60, color: t.line),
                      const SizedBox(height: 22),
                      Text(
                        card.back,
                        // A formula with its symbols, or a worked solution,
                        // is a column of steps and reads badly centred.
                        textAlign: card.back.contains('\n')
                            ? TextAlign.start
                            : TextAlign.center,
                        style: TextStyle(
                          fontSize: 18,
                          height: 1.45,
                          color: t.textSecondary,
                        ),
                      ),
                      if (card.sourcePage != null) ...[
                        const SizedBox(height: 14),
                        if (onReference != null)
                          TextButton.icon(
                            onPressed: onReference,
                            style: TextButton.styleFrom(
                              foregroundColor: t.accentText,
                            ),
                            icon: const Icon(Icons.menu_book_rounded, size: 16),
                            label: Text(
                              'Reference · page ${card.sourcePage}',
                              style: AppTokens.mono(
                                size: 11.5,
                                weight: FontWeight.w600,
                                color: t.accentText,
                              ),
                            ),
                          )
                        else
                          Text(
                            'page ${card.sourcePage}',
                            style: AppTokens.mono(size: 11, color: t.textFaint),
                          ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: revealed
                ? _GradeBar(onGrade: onGrade, state: srsStateOf(card))
                : SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: onReveal,
                      style: FilledButton.styleFrom(
                        backgroundColor: t.accent,
                        foregroundColor: t.accentText,
                        padding: const EdgeInsets.symmetric(vertical: 15),
                      ),
                      child: const Text('Show answer'),
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

/// The four grade buttons, each labelled with when it would bring the card
/// back.
///
/// Showing the interval is the difference between a guess and a choice:
/// without it "Hard" and "Good" are indistinguishable, and people default to
/// one of them forever.
class _GradeBar extends StatelessWidget {
  const _GradeBar({required this.onGrade, required this.state});

  final void Function(ReviewGrade)? onGrade;
  final SrsState state;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Row(
      children: [
        for (final grade in ReviewGrade.values) ...[
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: Material(
                color: grade == ReviewGrade.again ? t.fill : t.surface,
                borderRadius: BorderRadius.circular(Radii.control),
                child: InkWell(
                  borderRadius: BorderRadius.circular(Radii.control),
                  onTap: onGrade == null ? null : () => onGrade!(grade),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Column(
                      children: [
                        Text(
                          grade.label,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          _intervalLabel(grade),
                          style: AppTokens.mono(size: 10.5, color: t.textFaint),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  String _intervalLabel(ReviewGrade grade) {
    final next = applyReview(state, grade);
    final days = next.intervalDays;
    if (days <= 0) return 'now';
    if (days == 1) return '1 day';
    if (days < 30) return '$days days';
    if (days < 365) return '${(days / 30).round()} mo';
    return '${(days / 365).round()} yr';
  }
}

class _Done extends StatelessWidget {
  const _Done({
    required this.answered,
    required this.again,
    required this.seen,
  });

  final int answered;
  final int again;
  final int seen;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final nothingToDo = answered == 0;

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              nothingToDo
                  ? Icons.check_circle_outline_rounded
                  : Icons.celebration_outlined,
              size: 46,
              color: t.accentText,
            ),
            const SizedBox(height: 18),
            Text(
              nothingToDo ? 'Nothing due right now' : 'Session complete',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              nothingToDo
                  ? 'Every card in this deck is scheduled for later. Come '
                        'back when one is due — reviewing early is what makes '
                        'spacing stop working.'
                  : '$seen ${seen == 1 ? 'card' : 'cards'} reviewed'
                        '${again > 0 ? ', $again needed another look' : ''}.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.5, color: t.textMuted),
            ),
            const SizedBox(height: 26),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              style: FilledButton.styleFrom(
                backgroundColor: t.accent,
                foregroundColor: t.accentText,
              ),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }
}
