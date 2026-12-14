import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/design.dart';
import '../../core/db/database.dart';
import 'flashcard_study_page.dart';
import 'flashcards_providers.dart';
import 'flashcards_repository.dart';
import 'srs.dart';

/// One deck: what is in it, and the way into a study session.
class FlashcardDeckPage extends ConsumerWidget {
  const FlashcardDeckPage({super.key, required this.deckId});

  final String deckId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final cards = ref.watch(deckCardsProvider(deckId));
    final summary = ref.watch(deckSummariesProvider).asData?.value.where(
          (d) => d.deck.id == deckId,
        );
    final deck = summary?.isEmpty ?? true ? null : summary!.first;

    return Scaffold(
      backgroundColor: t.canvas,
      appBar: AppBar(
        title: Text(deck?.deck.title ?? 'Deck'),
        backgroundColor: t.canvas,
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            tooltip: 'Add card',
            icon: const Icon(Icons.add_rounded),
            onPressed: () => _addCard(context, ref),
          ),
        ],
      ),
      bottomNavigationBar: deck == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: deck.hasWork
                        ? () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => FlashcardStudyPage(
                                  deckId: deckId,
                                  deckTitle: deck.deck.title,
                                  documentId: deck.deck.documentId,
                                ),
                              ),
                            )
                        : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: t.accent,
                      foregroundColor: t.accentText,
                      disabledBackgroundColor: t.fill,
                      disabledForegroundColor: t.textFaint,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                    ),
                    child: Text(
                      deck.hasWork
                          ? 'Study ${deck.waiting}'
                          : 'All caught up',
                    ),
                  ),
                ),
              ),
            ),
      body: cards.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('$e')),
        data: (list) {
          if (list.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 44),
                child: Text(
                  'This deck has no cards yet. Add one with the + button.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.5,
                    color: t.textMuted,
                  ),
                ),
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            itemCount: list.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, i) => _CardRow(card: list[i]),
          );
        },
      ),
    );
  }

  Future<void> _addCard(BuildContext context, WidgetRef ref) async {
    final draft = await showDialog<DraftCard>(
      context: context,
      builder: (_) => const _CardDialog(),
    );
    if (draft == null) return;
    await ref.read(flashcardsRepositoryProvider).addCards(deckId, [draft]);
  }
}

class _CardRow extends ConsumerWidget {
  const _CardRow({required this.card});

  final Flashcard card;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final state = srsStateOf(card);

    return Material(
      color: t.surface,
      borderRadius: BorderRadius.circular(Radii.control),
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.control),
        onTap: () async {
          final edited = await showDialog<DraftCard>(
            context: context,
            builder: (_) => _CardDialog(initial: card),
          );
          if (edited == null) return;
          await ref.read(flashcardsRepositoryProvider).updateCard(
                card.id,
                front: edited.front,
                back: edited.back,
                hint: edited.hint,
              );
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      card.front,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      card.back,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: t.textMuted),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _scheduleLabel(state),
                      style: AppTokens.mono(
                        size: 10.5,
                        color: state.isLeech ? t.accentText : t.textFaint,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Delete card',
                icon: Icon(Icons.close_rounded, size: 18, color: t.textFaint),
                onPressed: () =>
                    ref.read(flashcardsRepositoryProvider).deleteCard(card.id),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _scheduleLabel(SrsState state) {
    if (state.isNew) return 'NEW';
    if (state.isLeech) return 'LEECH · ${state.lapses} lapses';
    final due = state.dueAt;
    if (due == null) return 'NEW';
    final days = due.difference(DateTime.now()).inDays;
    if (days <= 0) return 'DUE';
    if (days == 1) return 'DUE TOMORROW';
    return 'DUE IN $days DAYS';
  }
}

class _CardDialog extends StatefulWidget {
  const _CardDialog({this.initial});

  final Flashcard? initial;

  @override
  State<_CardDialog> createState() => _CardDialogState();
}

class _CardDialogState extends State<_CardDialog> {
  late final TextEditingController _front =
      TextEditingController(text: widget.initial?.front ?? '');
  late final TextEditingController _back =
      TextEditingController(text: widget.initial?.back ?? '');
  late final TextEditingController _hint =
      TextEditingController(text: widget.initial?.hint ?? '');

  @override
  void dispose() {
    _front.dispose();
    _back.dispose();
    _hint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.initial == null ? 'New card' : 'Edit card'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _front,
              autofocus: true,
              minLines: 1,
              maxLines: 3,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'Front'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _back,
              minLines: 1,
              maxLines: 4,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'Back'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _hint,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Hint (optional)',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            final front = _front.text.trim();
            final back = _back.text.trim();
            if (front.isEmpty || back.isEmpty) return;
            Navigator.pop(
              context,
              DraftCard(
                front: front,
                back: back,
                hint: _hint.text.trim().isEmpty ? null : _hint.text.trim(),
              ),
            );
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
