import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/services/session_time_edit.dart';

ReadingSession _session({
  int pausedTotalMs = 0,
  List<PauseInterval> pauseIntervals = const [],
  bool unfinished = false,
}) {
  const oldStart = 1700000000000;
  return ReadingSession(
    id: 'time-edit-entry',
    startedAtUtc: oldStart,
    endedAtUtc: unfinished ? null : oldStart + 30 * 60 * 1000,
    durationMs: 30 * 60 * 1000,
    pausedTotalMs: pausedTotalMs,
    pauseIntervals: pauseIntervals,
    tzOffsetMin: 0,
    subjectId: 'reading',
    note: 'Chapter notes',
    source: 'manual',
    createdAt: oldStart - 1000,
    updatedAt: oldStart,
  );
}

void main() {
  group('SessionTimeEdit', () {
    test('stores exact times as UTC and preserves session identity', () {
      final session = _session();
      final start = DateTime(2026, 12, 1, 9, 15);
      final end = DateTime(2026, 12, 1, 10, 45);

      final updated = SessionTimeEdit.apply(
        session: session,
        startLocal: start,
        endLocal: end,
        updatedAtUtc: 1800000000000,
      );

      expect(updated.startedAtUtc, start.toUtc().millisecondsSinceEpoch);
      expect(updated.endedAtUtc, end.toUtc().millisecondsSinceEpoch);
      expect(updated.durationMs, const Duration(minutes: 90).inMilliseconds);
      expect(updated.tzOffsetMin, start.timeZoneOffset.inMinutes);
      expect(updated.id, session.id);
      expect(updated.createdAt, session.createdAt);
      expect(updated.note, session.note);
      expect(updated.subjectId, session.subjectId);
      expect(updated.updatedAt, 1800000000000);
    });

    test('rejects an end time equal to or before the start time', () {
      final start = DateTime(2026, 12, 1, 10);
      expect(
        () => SessionTimeEdit.apply(
          session: _session(),
          startLocal: start,
          endLocal: start,
          updatedAtUtc: 1,
        ),
        throwsFormatException,
      );
      expect(
        () => SessionTimeEdit.apply(
          session: _session(),
          startLocal: start,
          endLocal: start.subtract(const Duration(minutes: 1)),
          updatedAtUtc: 1,
        ),
        throwsFormatException,
      );
    });

    test('rejects ranges longer than one day', () {
      final start = DateTime(2026, 12, 1);
      expect(
        () => SessionTimeEdit.apply(
          session: _session(),
          startLocal: start,
          endLocal: start.add(const Duration(days: 1, minutes: 1)),
          updatedAtUtc: 1,
        ),
        throwsFormatException,
      );
    });

    test('edits active duration while preserving recorded pause timestamps', () {
      const oldStart = 1700000000000;
      final pause = PauseInterval(
        startedAtUtc: oldStart + const Duration(minutes: 10).inMilliseconds,
        endedAtUtc: oldStart + const Duration(minutes: 15).inMilliseconds,
      );
      final session = _session(
        pausedTotalMs: const Duration(minutes: 5).inMilliseconds,
        pauseIntervals: [pause],
      );

      final updated = SessionTimeEdit.applyDuration(
        session: session,
        durationMs: const Duration(minutes: 45).inMilliseconds,
        updatedAtUtc: 1800000000000,
      );

      expect(updated.startedAtUtc, oldStart - const Duration(minutes: 20).inMilliseconds);
      expect(updated.endedAtUtc, session.endedAtUtc);
      expect(updated.durationMs, const Duration(minutes: 45).inMilliseconds);
      expect(updated.pausedTotalMs, session.pausedTotalMs);
      expect(updated.pauseIntervals, [pause]);
      expect(updated.activeDurationMs(), const Duration(minutes: 45).inMilliseconds);
      expect(updated.id, session.id);
      expect(updated.createdAt, session.createdAt);
      expect(updated.updatedAt, 1800000000000);
    });

    test('rejects a duration that would move a recorded pause outside the session', () {
      const oldStart = 1700000000000;
      final session = _session(
        pausedTotalMs: const Duration(minutes: 5).inMilliseconds,
        pauseIntervals: [
          PauseInterval(
            startedAtUtc: oldStart + const Duration(minutes: 10).inMilliseconds,
            endedAtUtc: oldStart + const Duration(minutes: 15).inMilliseconds,
          ),
        ],
      );

      expect(
        () => SessionTimeEdit.applyDuration(
          session: session,
          durationMs: const Duration(minutes: 10).inMilliseconds,
          updatedAtUtc: 1,
        ),
        throwsFormatException,
      );
    });

    test('rejects invalid duration and unfinished sessions', () {
      final session = _session();
      for (final duration in [0, SessionTimeEdit.maxActiveDurationMs + 1]) {
        expect(
          () => SessionTimeEdit.applyDuration(
            session: session,
            durationMs: duration,
            updatedAtUtc: 1,
          ),
          throwsFormatException,
        );
      }
      expect(
        () => SessionTimeEdit.applyDuration(
          session: _session(unfinished: true),
          durationMs: const Duration(minutes: 20).inMilliseconds,
          updatedAtUtc: 1,
        ),
        throwsStateError,
      );
    });

    test('refuses to rewrite paused sessions and their pause history', () {
      final start = DateTime(2026, 12, 1, 9);
      final session = _session(
        pausedTotalMs: const Duration(minutes: 5).inMilliseconds,
        pauseIntervals: [
          PauseInterval(
            startedAtUtc: start.toUtc().millisecondsSinceEpoch,
            endedAtUtc: start.add(const Duration(minutes: 5)).toUtc().millisecondsSinceEpoch,
          ),
        ],
      );

      expect(
        () => SessionTimeEdit.apply(
          session: session,
          startLocal: start,
          endLocal: start.add(const Duration(minutes: 30)),
          updatedAtUtc: 1,
        ),
        throwsStateError,
      );
    });

    test('refuses to edit an unfinished session', () {
      final start = DateTime(2026, 12, 1, 9);
      expect(
        () => SessionTimeEdit.apply(
          session: _session(unfinished: true),
          startLocal: start,
          endLocal: start.add(const Duration(minutes: 30)),
          updatedAtUtc: 1,
        ),
        throwsStateError,
      );
    });
  });
}
