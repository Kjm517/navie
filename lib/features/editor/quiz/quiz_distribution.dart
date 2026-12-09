/// How a quiz's length is split across the kinds the student picked.
///
/// Before this, identification was harvested first and allowed to fill the
/// whole quiz: ticking "multiple choice" and "identification" on a
/// figure-heavy chapter produced twenty-five identification items and no
/// multiple choice at all. And the model was asked for "N questions of these
/// kinds" with no per-kind count, so the split was whatever it felt like.
///
/// The rule now: the requested total is exact, divided as evenly as the kinds
/// allow, and a kind that comes up short hands its places to the other
/// selected kinds rather than shrinking the quiz.
library;

import 'quiz_models.dart';

/// Splits [count] evenly over [kinds]; the remainder goes to the earlier kinds
/// in [QuizKind] order, so the split is deterministic.
Map<QuizKind, int> allocateKinds(int count, Iterable<QuizKind> kinds) {
  final list = kinds.toSet().toList()..sort((a, b) => a.index.compareTo(b.index));
  if (list.isEmpty || count <= 0) return {};
  final base = count ~/ list.length;
  var remainder = count % list.length;
  return {
    for (final kind in list) kind: base + (remainder-- > 0 ? 1 : 0),
  };
}

/// Moves [amount] places away from [from] to the other kinds in [quotas],
/// one at a time in turn. Returns how many places could not be moved (only
/// non-zero when [from] is the sole kind).
int shiftQuota(Map<QuizKind, int> quotas, QuizKind from, int amount) {
  if (amount <= 0) return 0;
  final others = quotas.keys.where((k) => k != from).toList()
    ..sort((a, b) => a.index.compareTo(b.index));
  final take = amount.clamp(0, quotas[from] ?? 0);
  quotas[from] = (quotas[from] ?? 0) - take;
  if (others.isEmpty) {
    quotas[from] = (quotas[from] ?? 0) + take;
    return take;
  }
  for (var i = 0; i < take; i++) {
    final kind = others[i % others.length];
    quotas[kind] = (quotas[kind] ?? 0) + 1;
  }
  return 0;
}

/// Takes questions from each kind's [pools] up to its quota, backfills any
/// shortfall from other kinds' extras, and interleaves the result so the quiz
/// alternates kinds instead of running one block after another.
///
/// Returns at most [total] questions; fewer only when every pool together
/// holds fewer.
List<QuizQuestion> fillQuotas({
  required int total,
  required Map<QuizKind, int> quotas,
  required Map<QuizKind, List<QuizQuestion>> pools,
}) {
  final kinds = {...quotas.keys, ...pools.keys}.toList()
    ..sort((a, b) => a.index.compareTo(b.index));
  final taken = <QuizKind, int>{
    for (final k in kinds)
      k: (quotas[k] ?? 0).clamp(0, pools[k]?.length ?? 0),
  };
  var count = taken.values.fold<int>(0, (a, b) => a + b);
  // Backfill: one place at a time, in turn, from kinds that have spare.
  var progress = true;
  while (count < total && progress) {
    progress = false;
    for (final k in kinds) {
      if (count >= total) break;
      if ((taken[k] ?? 0) < (pools[k]?.length ?? 0)) {
        taken[k] = taken[k]! + 1;
        count++;
        progress = true;
      }
    }
  }
  // Overshoot only if quotas themselves summed past total.
  final queues = {
    for (final k in kinds) k: (pools[k] ?? const []).take(taken[k] ?? 0).toList(),
  };
  final out = <QuizQuestion>[];
  var index = 0;
  while (out.length < total && queues.values.any((q) => index < q.length)) {
    for (final k in kinds) {
      final q = queues[k]!;
      if (index < q.length && out.length < total) out.add(q[index]);
    }
    index++;
  }
  return out;
}
