/// SM-2 spaced repetition, as a pure function over card state.
///
/// Deliberately knows nothing about drift, Riverpod or the UI: scheduling is
/// the part of flashcards that is easy to get subtly wrong and impossible to
/// eyeball, so it is kept where it can be tested exhaustively without a
/// database. `flashcards_srs_test.dart` is the specification.
///
/// The algorithm is Piotr Wozniak's SM-2, with one deliberate deviation noted
/// at [ReviewGrade.again].
library;

import 'dart:math' as math;

/// What the learner said after seeing the answer.
///
/// Four buttons rather than SM-2's six-point scale: nobody can honestly
/// distinguish "4" from "5" about their own recall, and asking them to try
/// produces noise, not signal. These map onto the quality values that
/// actually change the arithmetic.
enum ReviewGrade {
  /// Forgot it.
  ///
  /// **The one deviation from SM-2.** The paper resets the interval to 1 day;
  /// this sets it to zero and makes the card due immediately, so it comes
  /// back later in the same sitting. A card you just failed and will not see
  /// again until tomorrow is a card you have not learned — the repetition has
  /// to happen while the correction is fresh.
  again,

  /// Recalled, but it was a struggle.
  hard,

  /// Recalled correctly.
  good,

  /// Instant, effortless recall.
  easy,
}

extension ReviewGradeX on ReviewGrade {
  /// SM-2's quality value. Below 3 is a lapse.
  int get quality => switch (this) {
        ReviewGrade.again => 2,
        ReviewGrade.hard => 3,
        ReviewGrade.good => 4,
        ReviewGrade.easy => 5,
      };

  bool get isLapse => quality < 3;

  String get label => switch (this) {
        ReviewGrade.again => 'Again',
        ReviewGrade.hard => 'Hard',
        ReviewGrade.good => 'Good',
        ReviewGrade.easy => 'Easy',
      };
}

/// A card's scheduling state. Mirrors the SM-2 columns on `Flashcards`.
class SrsState {
  const SrsState({
    this.ease = defaultEase,
    this.intervalDays = 0,
    this.repetitions = 0,
    this.lapses = 0,
    this.dueAt,
    this.lastReviewedAt,
  });

  /// SM-2 starts every card at 2.5.
  static const double defaultEase = 2.5;

  /// SM-2's floor. Below this a difficult card's interval would collapse
  /// towards daily forever, which is indistinguishable from not scheduling.
  static const double minimumEase = 1.3;

  /// First successful review: see it again tomorrow.
  static const int firstInterval = 1;

  /// Second: SM-2's fixed six days, before ease starts compounding.
  static const int secondInterval = 6;

  /// Ten years. Not a real limit, a sanity rail — without it a long-lived
  /// easy card's interval compounds into dates that overflow formatting and
  /// read as nonsense ("due in 2451").
  static const int maximumIntervalDays = 3650;

  final double ease;
  final int intervalDays;
  final int repetitions;
  final int lapses;
  final DateTime? dueAt;
  final DateTime? lastReviewedAt;

  /// Never reviewed. New cards are introduced by the session builder rather
  /// than being "due", so this is a distinct state from overdue.
  bool get isNew => lastReviewedAt == null;

  /// Learned once and then forgotten at least once.
  bool get isLeech => lapses >= 4;

  bool isDue(DateTime now) {
    final due = dueAt;
    if (due == null) return true;
    return !due.isAfter(now);
  }

  SrsState copyWith({
    double? ease,
    int? intervalDays,
    int? repetitions,
    int? lapses,
    DateTime? dueAt,
    DateTime? lastReviewedAt,
  }) {
    return SrsState(
      ease: ease ?? this.ease,
      intervalDays: intervalDays ?? this.intervalDays,
      repetitions: repetitions ?? this.repetitions,
      lapses: lapses ?? this.lapses,
      dueAt: dueAt ?? this.dueAt,
      lastReviewedAt: lastReviewedAt ?? this.lastReviewedAt,
    );
  }

  @override
  String toString() =>
      'SrsState(ease: ${ease.toStringAsFixed(2)}, interval: $intervalDays, '
      'reps: $repetitions, lapses: $lapses, due: $dueAt)';
}

/// Applies one review to [state] and returns the new state.
///
/// Pure: [now] is injected so tests do not race the clock, and so a review
/// recorded offline can be replayed with the time it actually happened.
SrsState applyReview(
  SrsState state,
  ReviewGrade grade, {
  DateTime? now,
}) {
  final at = (now ?? DateTime.now()).toUtc();
  final ease = _nextEase(state.ease, grade);

  if (grade.isLapse) {
    // Lapse: the card re-enters learning. Repetitions reset, so the next
    // success starts again at one day rather than resuming the old interval —
    // the whole point of a lapse is that the old interval was too long.
    return SrsState(
      ease: ease,
      intervalDays: 0,
      repetitions: 0,
      lapses: state.lapses + 1,
      // Due immediately: see the note on ReviewGrade.again.
      dueAt: at,
      lastReviewedAt: at,
    );
  }

  final interval = _nextInterval(state, grade, ease);
  return SrsState(
    ease: ease,
    intervalDays: interval,
    repetitions: state.repetitions + 1,
    lapses: state.lapses,
    dueAt: at.add(Duration(days: interval)),
    lastReviewedAt: at,
  );
}

/// SM-2's ease update: `EF' = EF + (0.1 - (5-q) * (0.08 + (5-q) * 0.02))`.
///
/// Quality 4 leaves ease untouched, 5 raises it by 0.1, 3 drops it by 0.14,
/// and anything lower drops it further.
double _nextEase(double current, ReviewGrade grade) {
  final q = grade.quality;
  final delta = 0.1 - (5 - q) * (0.08 + (5 - q) * 0.02);
  final next = current + delta;
  return next < SrsState.minimumEase ? SrsState.minimumEase : next;
}

int _nextInterval(SrsState state, ReviewGrade grade, double ease) {
  final int base;
  if (state.repetitions == 0) {
    base = SrsState.firstInterval;
  } else if (state.repetitions == 1) {
    base = SrsState.secondInterval;
  } else {
    // Compound from the interval actually served, not from a recomputed
    // ideal: a card answered late has earned its longer gap.
    base = math.max(1, (state.intervalDays * ease).round());
  }

  // `hard` still advances — it was a correct answer — but at a fraction of
  // the step, so a card the learner is scraping through does not jump to a
  // fortnight. SM-2 proper makes no such distinction; without it, "Hard" and
  // "Good" differ only in ease and the button feels inert.
  final scaled = grade == ReviewGrade.hard ? (base * 0.6).round() : base;

  return scaled.clamp(1, SrsState.maximumIntervalDays);
}

/// Builds one study session from a deck.
///
/// Due cards come first and in due order (most overdue first), then new cards
/// up to [newCardLimit]. Mixing new cards in early feels friendlier but makes
/// a backlog permanent: every new card introduced today is another review
/// tomorrow, and the queue never drains.
List<T> buildSession<T>(
  Iterable<T> cards, {
  required SrsState Function(T) stateOf,
  required DateTime now,
  int newCardLimit = 20,
  int sessionLimit = 60,
}) {
  final due = <T>[];
  final fresh = <T>[];

  for (final card in cards) {
    final state = stateOf(card);
    if (state.isNew) {
      fresh.add(card);
    } else if (state.isDue(now)) {
      due.add(card);
    }
  }

  due.sort((a, b) {
    final x = stateOf(a).dueAt;
    final y = stateOf(b).dueAt;
    if (x == null || y == null) return 0;
    return x.compareTo(y);
  });

  final session = <T>[
    ...due,
    ...fresh.take(math.max(0, newCardLimit)),
  ];
  if (session.length <= sessionLimit) return session;
  return session.sublist(0, sessionLimit);
}

/// How many cards in [cards] are waiting right now — the number worth showing
/// on a deck tile.
({int due, int fresh}) countWaiting<T>(
  Iterable<T> cards, {
  required SrsState Function(T) stateOf,
  required DateTime now,
}) {
  var due = 0;
  var fresh = 0;
  for (final card in cards) {
    final state = stateOf(card);
    if (state.isNew) {
      fresh++;
    } else if (state.isDue(now)) {
      due++;
    }
  }
  return (due: due, fresh: fresh);
}
