import 'package:flutter_test/flutter_test.dart';
import 'package:notably/features/flashcards/srs.dart';

/// The specification for spaced repetition.
///
/// Scheduling is invisible: a card scheduled wrongly looks exactly like a card
/// scheduled correctly until weeks later, when the learner quietly stops
/// remembering things. There is nothing to eyeball, so the arithmetic is
/// pinned here instead.
final _t0 = DateTime.utc(2026, 3, 1, 9);

void main() {
  group('ease', () {
    test('a new card starts at SM-2\'s 2.5', () {
      expect(const SrsState().ease, 2.5);
    });

    test('"good" leaves ease untouched — quality 4 is the neutral point', () {
      final after = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      expect(after.ease, closeTo(2.5, 1e-9));
    });

    test('"easy" raises ease by 0.1', () {
      final after = applyReview(const SrsState(), ReviewGrade.easy, now: _t0);
      expect(after.ease, closeTo(2.6, 1e-9));
    });

    test('"hard" lowers ease by 0.14', () {
      final after = applyReview(const SrsState(), ReviewGrade.hard, now: _t0);
      expect(after.ease, closeTo(2.36, 1e-9));
    });

    test('"again" lowers ease by 0.32', () {
      final after = applyReview(const SrsState(), ReviewGrade.again, now: _t0);
      expect(after.ease, closeTo(2.18, 1e-9));
    });

    test('ease never falls below 1.3, however often a card is failed', () {
      var state = const SrsState();
      for (var i = 0; i < 40; i++) {
        state = applyReview(state, ReviewGrade.again, now: _t0);
      }
      expect(state.ease, SrsState.minimumEase);
    });
  });

  group('interval growth', () {
    test('first success is one day out', () {
      final after = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      expect(after.intervalDays, 1);
      expect(after.dueAt, _t0.add(const Duration(days: 1)));
    });

    test('second success is six days out, before ease compounds', () {
      var state = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      state = applyReview(state, ReviewGrade.good, now: _t0);
      expect(state.intervalDays, 6);
    });

    test('third success multiplies by ease', () {
      var state = const SrsState();
      for (var i = 0; i < 3; i++) {
        state = applyReview(state, ReviewGrade.good, now: _t0);
      }
      // 6 * 2.5 = 15
      expect(state.intervalDays, 15);
    });

    test('intervals compound, so a long-known card is seen rarely', () {
      var state = const SrsState();
      for (var i = 0; i < 8; i++) {
        state = applyReview(state, ReviewGrade.good, now: _t0);
      }
      expect(state.intervalDays, greaterThan(300));
    });

    test('"hard" still advances, but at a fraction of the step', () {
      var good = const SrsState();
      var hard = const SrsState();
      for (var i = 0; i < 3; i++) {
        good = applyReview(good, ReviewGrade.good, now: _t0);
        hard = applyReview(hard, ReviewGrade.hard, now: _t0);
      }
      expect(hard.intervalDays, lessThan(good.intervalDays));
      // The button has to do something — equal intervals make it inert.
      expect(hard.intervalDays, greaterThanOrEqualTo(1));
    });

    test('interval is capped, so a date stays something a human can read', () {
      var state = const SrsState();
      for (var i = 0; i < 40; i++) {
        state = applyReview(state, ReviewGrade.easy, now: _t0);
      }
      expect(state.intervalDays, SrsState.maximumIntervalDays);
    });
  });

  group('lapses', () {
    test('"again" sends the card back to the start of learning', () {
      var state = const SrsState();
      for (var i = 0; i < 4; i++) {
        state = applyReview(state, ReviewGrade.good, now: _t0);
      }
      expect(state.repetitions, 4);

      final lapsed = applyReview(state, ReviewGrade.again, now: _t0);
      expect(lapsed.repetitions, 0);
      expect(lapsed.intervalDays, 0);
      expect(lapsed.lapses, 1);
    });

    test('a lapsed card is due immediately, not tomorrow', () {
      // The deviation from SM-2: a card you just failed has to come back in
      // the same sitting, while the correction is fresh.
      final lapsed =
          applyReview(const SrsState(), ReviewGrade.again, now: _t0);
      expect(lapsed.dueAt, _t0);
      expect(lapsed.isDue(_t0), isTrue);
    });

    test('recovery restarts at one day, not at the old interval', () {
      var state = const SrsState();
      for (var i = 0; i < 5; i++) {
        state = applyReview(state, ReviewGrade.good, now: _t0);
      }
      final before = state.intervalDays;
      state = applyReview(state, ReviewGrade.again, now: _t0);
      state = applyReview(state, ReviewGrade.good, now: _t0);

      expect(state.intervalDays, 1);
      expect(state.intervalDays, lessThan(before));
    });

    test('lapses accumulate and surface a leech', () {
      var state = const SrsState();
      expect(state.isLeech, isFalse);
      for (var i = 0; i < 4; i++) {
        state = applyReview(state, ReviewGrade.good, now: _t0);
        state = applyReview(state, ReviewGrade.again, now: _t0);
      }
      expect(state.lapses, 4);
      expect(state.isLeech, isTrue);
    });
  });

  group('due dates', () {
    test('a never-reviewed card is new, not due', () {
      const state = SrsState();
      expect(state.isNew, isTrue);
    });

    test('a card is not due before its date', () {
      final state = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      expect(state.isDue(_t0.add(const Duration(hours: 23))), isFalse);
    });

    test('a card is due exactly on its date, not a tick after', () {
      final state = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      expect(state.isDue(state.dueAt!), isTrue);
    });

    test('an overdue card stays due', () {
      final state = applyReview(const SrsState(), ReviewGrade.good, now: _t0);
      expect(state.isDue(_t0.add(const Duration(days: 400))), isTrue);
    });
  });

  group('session building', () {
    ({String id, SrsState state}) card(String id, SrsState state) =>
        (id: id, state: state);

    SrsState stateOf(({String id, SrsState state}) c) => c.state;

    test('serves due cards before new ones', () {
      final cards = [
        card('new', const SrsState()),
        card(
          'due',
          SrsState(
            repetitions: 2,
            intervalDays: 3,
            dueAt: _t0.subtract(const Duration(days: 1)),
            lastReviewedAt: _t0.subtract(const Duration(days: 4)),
          ),
        ),
      ];
      final session = buildSession(cards, stateOf: stateOf, now: _t0);
      expect(session.map((c) => c.id), ['due', 'new']);
    });

    test('most overdue first', () {
      final cards = [
        card(
          'slightly',
          SrsState(
            repetitions: 1,
            dueAt: _t0.subtract(const Duration(hours: 1)),
            lastReviewedAt: _t0,
          ),
        ),
        card(
          'badly',
          SrsState(
            repetitions: 1,
            dueAt: _t0.subtract(const Duration(days: 30)),
            lastReviewedAt: _t0,
          ),
        ),
      ];
      final session = buildSession(cards, stateOf: stateOf, now: _t0);
      expect(session.first.id, 'badly');
    });

    test('leaves out cards that are not yet due', () {
      final cards = [
        card(
          'later',
          SrsState(
            repetitions: 2,
            dueAt: _t0.add(const Duration(days: 5)),
            lastReviewedAt: _t0,
          ),
        ),
      ];
      expect(buildSession(cards, stateOf: stateOf, now: _t0), isEmpty);
    });

    test('caps new cards, so today does not mortgage tomorrow', () {
      final cards = [
        for (var i = 0; i < 100; i++) card('new$i', const SrsState()),
      ];
      final session =
          buildSession(cards, stateOf: stateOf, now: _t0, newCardLimit: 5);
      expect(session, hasLength(5));
    });

    test('caps the whole session even when every card is due', () {
      final cards = [
        for (var i = 0; i < 500; i++)
          card(
            'due$i',
            SrsState(
              repetitions: 1,
              dueAt: _t0.subtract(const Duration(days: 1)),
              lastReviewedAt: _t0,
            ),
          ),
      ];
      final session =
          buildSession(cards, stateOf: stateOf, now: _t0, sessionLimit: 40);
      expect(session, hasLength(40));
    });

    test('an empty deck gives an empty session rather than throwing', () {
      expect(
        buildSession(<({String id, SrsState state})>[],
            stateOf: stateOf, now: _t0),
        isEmpty,
      );
    });

    test('counts what is waiting, split by new and due', () {
      final cards = [
        card('new1', const SrsState()),
        card('new2', const SrsState()),
        card(
          'due',
          SrsState(
            repetitions: 1,
            dueAt: _t0.subtract(const Duration(days: 2)),
            lastReviewedAt: _t0,
          ),
        ),
        card(
          'later',
          SrsState(
            repetitions: 1,
            dueAt: _t0.add(const Duration(days: 2)),
            lastReviewedAt: _t0,
          ),
        ),
      ];
      final counts = countWaiting(cards, stateOf: stateOf, now: _t0);
      expect(counts.due, 1);
      expect(counts.fresh, 2);
    });
  });

  group('a realistic month', () {
    test('a card answered well is seen a handful of times, not daily', () {
      var state = const SrsState();
      var now = _t0;
      var reviews = 0;
      final end = _t0.add(const Duration(days: 30));

      while (now.isBefore(end)) {
        if (state.isNew || state.isDue(now)) {
          state = applyReview(state, ReviewGrade.good, now: now);
          reviews++;
        }
        now = now.add(const Duration(days: 1));
      }

      // 1, 6, 15 … four or five sittings in a month, not thirty.
      expect(reviews, lessThanOrEqualTo(6));
      expect(reviews, greaterThanOrEqualTo(3));
    });

    test('a card that keeps being forgotten keeps coming back', () {
      var state = const SrsState();
      var now = _t0;
      var reviews = 0;
      final end = _t0.add(const Duration(days: 30));

      while (now.isBefore(end)) {
        if (state.isNew || state.isDue(now)) {
          state = applyReview(state, ReviewGrade.again, now: now);
          reviews++;
        }
        now = now.add(const Duration(days: 1));
      }

      expect(reviews, 30);
      expect(state.lapses, 30);
    });
  });
}
