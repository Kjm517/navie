import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/design.dart';
import 'identification_art_service.dart';
import 'identification_grading.dart';
import 'identification_view.dart';
import 'quiz_models.dart';

/// Picture plus inputs for one identification item, in its answer mode.
///
/// Grading is local and strict; only a typed answer that is a shortening or
/// an elaboration of the key goes to the model, and a failed model call
/// leaves the part wrong rather than guessing in the student's favour.
class IdentificationAnswerPanel extends ConsumerStatefulWidget {
  const IdentificationAnswerPanel({
    super.key,
    required this.documentId,
    required this.question,
    required this.draft,
    required this.revealed,
    required this.answer,
    required this.onAnswered,
    this.tablet = false,
  });

  final String documentId;
  final QuizQuestion question;
  final IdentificationDraft draft;
  final bool revealed;
  final QuizAnswer? answer;
  final ValueChanged<QuizAnswer> onAnswered;
  final bool tablet;

  @override
  ConsumerState<IdentificationAnswerPanel> createState() =>
      _IdentificationAnswerPanelState();
}

class _IdentificationAnswerPanelState
    extends ConsumerState<IdentificationAnswerPanel> {
  final _controllers = <String, TextEditingController>{};
  bool _grading = false;

  /// Whether the figure loaded; null while it is loading. A hotspot answer
  /// is taps on the figure, so without it the student needs another way on.
  bool? _figureLoaded;

  /// Bumped by Retry to rebuild the figure, which loads it again.
  int _figureAttempt = 0;

  IdentificationItem get _item => widget.question.ident!;

  TextEditingController _controller(String id) => _controllers.putIfAbsent(
    id,
    () => TextEditingController(text: widget.draft.written[id] ?? '')
      ..addListener(() => widget.draft.written[id] = _controllers[id]!.text),
  );

  @override
  void didUpdateWidget(IdentificationAnswerPanel old) {
    super.didUpdateWidget(old);
    if (!identical(old.question, widget.question)) {
      for (final c in _controllers.values) {
        c.dispose();
      }
      _controllers.clear();
      _figureLoaded = null;
    }
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _check() async {
    if (_grading || widget.revealed) return;
    setState(() => _grading = true);
    final item = _item;
    final graded = gradeDraft(item, widget.draft);
    // What was submitted, frozen: edits made while the model is grading must
    // not change the answer being graded.
    final written = Map<String, String>.of(widget.draft.written);
    final local = answerFromParts(graded.parts);
    final submission = _settle(item, graded, written);
    widget.draft.submit(local, submission);
    // Bounded even with the quiz timer off: a grading call that never
    // returns must not leave Check on "Checking…" for good. A verdict
    // arriving within the deadline still counts.
    QuizAnswer answer;
    try {
      answer = await submission.timeout(kPendingGradeWait, onTimeout: () => local);
    } catch (_) {
      answer = local;
    }
    if (!mounted) return;
    setState(() => _grading = false);
    widget.onAnswered(answer);
  }

  Future<QuizAnswer> _settle(
    IdentificationItem item,
    ({List<QuizPartAnswer> parts, List<String> undecided}) graded,
    Map<String, String> written,
  ) async {
    var parts = graded.parts;
    if (graded.undecided.isNotEmpty) {
      final service = ref.read(identificationArtServiceProvider);
      final accepted = <String>{};
      for (final id in graded.undecided) {
        final target = item.targetById(id);
        if (target == null) continue;
        try {
          final ok = await service.gradeSemantically(
            semanticGradePrompt(
              written: written[id] ?? '',
              target: target,
              otherAnswers: [for (final t in item.targets) t.answer],
            ),
          );
          if (ok) accepted.add(id);
        } catch (e) {
          debugPrint('Semantic grading failed, part stays wrong: $e');
        }
      }
      parts = settleUndecided(parts, accepted);
    }
    return answerFromParts(parts);
  }

  /// Records a hotspot question whose figure would not load as unanswered,
  /// so an untimed quiz can still move on.
  void _skip() {
    if (widget.revealed || _grading) return;
    widget.draft.taps.clear();
    widget.onAnswered(answerFromParts(gradeDraft(_item, widget.draft).parts));
  }

  QuizPartAnswer? _part(String id) {
    for (final p in widget.answer?.parts ?? const <QuizPartAnswer>[]) {
      if (p.targetId == id) return p;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final item = _item;
    final hotspot = item.mode == IdentificationMode.hotspot;
    final asked = item.askedTargets;
    final taps = [
      for (var i = 0; i < widget.draft.taps.length; i++)
        (
          x: widget.draft.taps[i].x,
          y: widget.draft.taps[i].y,
          correct: widget.revealed && i < asked.length
              ? _part(asked[i].id)?.correct
              : null,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        IdentificationView(
          key: ValueKey(_figureAttempt),
          documentId: widget.documentId,
          item: item,
          revealed: widget.revealed,
          height: widget.tablet ? 360 : 260,
          taps: taps,
          onAspect: (a) => widget.draft.aspect = a,
          onLoaded: (ok) {
            if (mounted && _figureLoaded != ok) setState(() => _figureLoaded = ok);
          },
          onTap: hotspot && !widget.revealed
              ? (x, y) => setState(() {
                  if (widget.draft.taps.length >= asked.length) {
                    widget.draft.taps.removeLast();
                  }
                  widget.draft.taps.add((x: x, y: y));
                })
              : null,
        ),
        const SizedBox(height: 14),
        if (hotspot && !widget.revealed && _figureLoaded == false)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'The figure could not be loaded, so there is nothing to tap.',
                    style: TextStyle(color: t.textSecondary),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _figureLoaded = null;
                    _figureAttempt++;
                  }),
                  child: const Text('Retry'),
                ),
                TextButton(onPressed: _skip, child: const Text('Skip')),
              ],
            ),
          ),
        if (hotspot) ...[
          for (var i = 0; i < asked.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  _Badge(number: i + 1, active: i == widget.draft.taps.length),
                  const SizedBox(width: 10),
                  Expanded(child: Text(asked[i].answer)),
                  if (widget.revealed) _Verdict(ok: _part(asked[i].id)?.correct),
                  if (!widget.revealed && i < widget.draft.taps.length)
                    Icon(Icons.check_rounded, size: 18, color: t.textMuted),
                ],
              ),
            ),
          if (!widget.revealed && widget.draft.taps.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(widget.draft.taps.removeLast),
                icon: const Icon(Icons.undo_rounded, size: 16),
                label: const Text('Undo last tap'),
              ),
            ),
        ] else
          for (final target in asked)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  if (target.marker > 0) ...[
                    _Badge(number: target.marker, active: false),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: TextField(
                      controller: _controller(target.id),
                      enabled: !widget.revealed && !_grading,
                      style: TextStyle(fontSize: widget.tablet ? 18 : 15),
                      textInputAction: target == asked.last
                          ? TextInputAction.done
                          : TextInputAction.next,
                      onSubmitted: target == asked.last ? (_) => _check() : null,
                      decoration: InputDecoration(
                        hintText: asked.length == 1
                            ? 'Type your answer'
                            : 'Part ${target.marker}',
                        isDense: true,
                      ),
                    ),
                  ),
                  if (widget.revealed) ...[
                    const SizedBox(width: 8),
                    _Verdict(ok: _part(target.id)?.correct),
                  ],
                ],
              ),
            ),
        if (widget.revealed && asked.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              [
                for (final target in asked)
                  '${hotspot ? '' : '${target.marker}. '}${target.answer}',
              ].join('   '),
              style: TextStyle(color: t.textSecondary),
            ),
          ),
        if (!widget.revealed)
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: _grading ||
                      (hotspot && widget.draft.taps.length < asked.length)
                  ? null
                  : _check,
              child: Text(_grading ? 'Checking…' : 'Check'),
            ),
          ),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.number, required this.active});
  final int number;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Container(
      width: 26,
      height: 26,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? t.premium : t.fill,
        shape: BoxShape.circle,
      ),
      child: Text(
        '$number',
        style: AppTokens.mono(
          size: 12,
          color: active ? t.premiumOn : t.textSecondary,
        ),
      ),
    );
  }
}

class _Verdict extends StatelessWidget {
  const _Verdict({required this.ok});
  final bool? ok;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Icon(
      ok == true ? Icons.check_circle_rounded : Icons.cancel_rounded,
      size: 20,
      color: ok == true ? t.premiumText : t.textMuted,
    );
  }
}
