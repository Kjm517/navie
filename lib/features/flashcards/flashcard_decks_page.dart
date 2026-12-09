import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/design.dart';
import '../settings/entitlements.dart';
import 'flashcards_providers.dart';

/// Every deck the account has, with what is waiting in each.
class FlashcardDecksPage extends ConsumerWidget {
  const FlashcardDecksPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final decks = ref.watch(deckSummariesProvider);

    return Scaffold(
      backgroundColor: t.canvas,
      appBar: AppBar(
        title: const Text('Flashcards'),
        backgroundColor: t.canvas,
        surfaceTintColor: Colors.transparent,
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _createDeck(context, ref),
        backgroundColor: t.accent,
        foregroundColor: t.accentText,
        icon: const Icon(Icons.add_rounded),
        label: const Text('New deck'),
      ),
      body: decks.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => _Message(
          icon: Icons.error_outline_rounded,
          title: 'Could not load your decks',
          body: '$e',
        ),
        data: (list) {
          if (list.isEmpty) return const _EmptyState();
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
            itemCount: list.length + 1,
            separatorBuilder: (_, _) => const SizedBox(height: 10),
            itemBuilder: (context, i) {
              if (i == 0) return const _AllowanceBanner();
              return DeckTile(summary: list[i - 1]);
            },
          );
        },
      ),
    );
  }

  Future<void> _createDeck(BuildContext context, WidgetRef ref) async {
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => const _NewDeckDialog(),
    );
    if (title == null || title.trim().isEmpty) return;

    final repo = ref.read(flashcardsRepositoryProvider);
    final id = await repo.createDeck(title: title.trim(), cards: const []);
    if (!context.mounted) return;
    context.push('/flashcards/$id');
  }
}

/// How many generations are left, for anyone who is not premium.
///
/// Shown above the list rather than only at the moment of refusal: finding
/// out you are out of allowance *after* choosing a document and waiting for
/// extraction is the version of this that annoys people.
class _AllowanceBanner extends ConsumerWidget {
  const _AllowanceBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final entitlement = ref.watch(entitlementProvider).asData?.value;
    if (entitlement == null || entitlement.isPremium) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: t.fill,
        borderRadius: BorderRadius.circular(Radii.control),
      ),
      child: Row(
        children: [
          Icon(Icons.auto_awesome_rounded, size: 17, color: t.textMuted),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              entitlement.flashcardUsageLabel(),
              style: AppTokens.mono(size: 11.5, color: t.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

/// One deck: tap to study, ⋮ to delete. Shared by the deck list and the
/// per-document history in `FlashcardFlow`.
class DeckTile extends ConsumerWidget {
  const DeckTile({super.key, required this.summary});

  final DeckSummary summary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final deck = summary.deck;

    return Material(
      color: t.surface,
      borderRadius: BorderRadius.circular(Radii.card),
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.card),
        onTap: () => context.push('/flashcards/${deck.id}'),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 10, 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      deck.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Text(
                          '${deck.cardCount} ${deck.cardCount == 1 ? 'card' : 'cards'}',
                          style: AppTokens.mono(size: 11.5, color: t.textMuted),
                        ),
                        Text(
                          '  ·  ',
                          style:
                              AppTokens.mono(size: 11.5, color: t.textFaint),
                        ),
                        Text(
                          summary.statusLabel,
                          style: AppTokens.mono(
                            size: 11.5,
                            color: summary.hasWork ? t.accentText : t.textMuted,
                          ),
                        ),
                      ],
                    ),
                    if (deck.sourceLabel.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        deck.sourceLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: t.textFaint),
                      ),
                    ],
                  ],
                ),
              ),
              if (summary.hasWork)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                  decoration: BoxDecoration(
                    color: t.accentSoft,
                    borderRadius: BorderRadius.circular(Radii.inner),
                  ),
                  child: Text(
                    '${summary.waiting}',
                    style: AppTokens.mono(
                      size: 12,
                      weight: FontWeight.w700,
                      color: t.accentText,
                    ),
                  ),
                ),
              PopupMenuButton<String>(
                icon: Icon(Icons.more_vert_rounded, color: t.textMuted),
                onSelected: (value) async {
                  if (value == 'delete') {
                    await _confirmDelete(context, ref, deck.id, deck.title);
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'delete', child: Text('Delete deck')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    String deckId,
    String title,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete "$title"?'),
        content: const Text(
          'The deck and its cards go, along with the review history on them. '
          'This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(flashcardsRepositoryProvider).deleteDeck(deckId);
  }
}

class _NewDeckDialog extends StatefulWidget {
  const _NewDeckDialog();

  @override
  State<_NewDeckDialog> createState() => _NewDeckDialogState();
}

class _NewDeckDialogState extends State<_NewDeckDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New deck'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(hintText: 'Deck name'),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('Create'),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return const _Message(
      icon: Icons.style_outlined,
      title: 'No decks yet',
      body:
          'Open a notebook or PDF and tap the flashcards icon beside Quiz in '
          'the toolbar to generate a deck from it, or create an empty one and '
          'write the cards yourself.',
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: t.textFaint),
            const SizedBox(height: 16),
            Text(
              title,
              style: TextStyle(
                fontSize: 16.5,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              body,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.5, color: t.textMuted),
            ),
          ],
        ),
      ),
    );
  }
}
