import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/core/engine/stopwatch_engine.dart';
import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/repository/session_repository.dart';

class _DelayedRestoreRepository extends InMemorySessionRepository {
  final Completer<void> restoreGate;

  _DelayedRestoreRepository(
    List<ReadingSession> initial,
    this.restoreGate,
  ) : super(initial);

  @override
  Future<ReadingSession?> getActiveSession() async {
    await restoreGate.future;
    return super.getActiveSession();
  }
}

class _DelayedPauseRepository extends InMemorySessionRepository {
  final writing = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> updateSession(ReadingSession session) async {
    if (session.pausedAtUtc != null) {
      writing.complete();
      await release.future;
    }
    await super.updateSession(session);
  }
}

void main() {
  test('a slow pause cannot revive a stopped session', () async {
    final repository = _DelayedPauseRepository();
    var now = 100000;
    final timer = StopwatchNotifier(repository, nowUtcMs: () => now);
    addTearDown(timer.dispose);
    await timer.start();
    now += 20000;
    final pause = timer.pause();
    await repository.writing.future;
    now += 1500;
    final stop = timer.stop();
    await Future<void>.delayed(Duration.zero);
    now += 5000;
    repository.release.complete();
    await pause;
    final finished = await stop;
    expect(timer.state.status, StopwatchStatus.idle);
    expect(await repository.getActiveSession(), isNull);
    final saved = (await repository.getAllSessions()).single;
    expect(saved.endedAtUtc, 121500);
    expect(saved.durationMs, 20000);
    expect(finished!.pausedTotalMs, 1500);
  });

  test('a failed pause does not block a queued stop', () async {
    final repository = _DelayedPauseRepository();
    final timer = StopwatchNotifier(repository);
    addTearDown(timer.dispose);
    await timer.start();
    final pause = expectLater(timer.pause(), throwsStateError);
    await repository.writing.future;
    final stop = timer.stop(forceSave: true);
    repository.release.completeError(StateError('write failed'));
    await pause;
    expect(await stop, isNotNull);
    expect(timer.state.status, StopwatchStatus.idle);
  });

  group('Stopwatch active-session restoration', () {
    test('start waits for persisted active session before creating a new row', () async {
      final startedAt = DateTime.now().toUtc().millisecondsSinceEpoch - 60000;
      final persistedSession = ReadingSession(
        id: 'persisted-active',
        startedAtUtc: startedAt,
        endedAtUtc: null,
        durationMs: 0,
        tzOffsetMin: 0,
        subjectId: 'Reading',
        note: 'Existing session',
        source: 'timer',
        deviceId: 'local',
        createdAt: startedAt,
        updatedAt: startedAt,
      );
      final restoreGate = Completer<void>();
      final repository = _DelayedRestoreRepository([persistedSession], restoreGate);
      final notifier = StopwatchNotifier(repository);

      // Simulate a user tapping Start immediately after cold launch, before
      // the asynchronous database read has returned the active session.
      final start = notifier.start(subjectId: 'Coding', note: 'New session');
      await Future<void>.delayed(Duration.zero);

      expect(
        (await repository.getAllSessions()).where((s) => s.endedAtUtc == null),
        hasLength(1),
      );

      restoreGate.complete();
      await start;

      final activeSessions = (await repository.getAllSessions())
          .where((s) => s.endedAtUtc == null)
          .toList();
      expect(activeSessions, hasLength(1));
      expect(activeSessions.single.id, 'persisted-active');
      expect(notifier.state.currentSession?.id, 'persisted-active');
      notifier.dispose();
    });

    test('concurrent start taps create only one active session', () async {
      final repository = InMemorySessionRepository([]);
      final notifier = StopwatchNotifier(repository);

      await Future.wait([
        notifier.start(subjectId: 'Reading'),
        notifier.start(subjectId: 'Coding'),
      ]);

      final activeSessions = (await repository.getAllSessions())
          .where((s) => s.endedAtUtc == null)
          .toList();
      expect(activeSessions, hasLength(1));
      expect(notifier.state.currentSession?.id, activeSessions.single.id);
      notifier.dispose();
    });

    test('start, pause, resume and stop persist one completed session', () async {
      final repository = InMemorySessionRepository([]);
      final notifier = StopwatchNotifier(repository);

      await notifier.start(subjectId: 'Reading', note: 'Chapter 4');
      expect(notifier.state.status, StopwatchStatus.running);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await notifier.pause();
      expect(notifier.state.status, StopwatchStatus.paused);
      final pausedAt = notifier.state.currentSession?.pausedAtUtc;
      expect(pausedAt, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 25));

      await notifier.resume();
      expect(notifier.state.status, StopwatchStatus.running);
      expect(notifier.state.currentSession?.pausedAtUtc, isNull);
      expect(notifier.state.currentSession!.pausedTotalMs, greaterThan(0));
      expect(notifier.state.currentSession!.pauseIntervals, hasLength(1));
      expect(
        notifier.state.currentSession!.pauseIntervals.single.startedAtUtc,
        pausedAt,
      );
      expect(
        notifier.state.currentSession!.pauseIntervals.single.endedAtUtc,
        greaterThan(pausedAt!),
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final finished = await notifier.stop(minSessionDurationMs: 0);

      expect(finished, isNotNull);
      expect(finished!.endedAtUtc, isNotNull);
      expect(finished.durationMs, greaterThan(0));
      expect(notifier.state.status, StopwatchStatus.idle);

      final saved = await repository.getAllSessions();
      expect(saved, hasLength(1));
      expect(saved.single.id, finished.id);
      expect(saved.single.durationMs, finished.durationMs);
      expect(saved.single.pausedTotalMs, finished.pausedTotalMs);
      expect(saved.single.pauseIntervals, hasLength(1));
      notifier.dispose();
    });

    test('stopping while paused persists the final pause interval', () async {
      final repository = InMemorySessionRepository([]);
      final notifier = StopwatchNotifier(repository);

      await notifier.start(subjectId: 'Reading');
      await Future<void>.delayed(const Duration(milliseconds: 15));
      await notifier.pause();
      final pausedAt = notifier.state.currentSession!.pausedAtUtc!;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final finished = await notifier.stop(minSessionDurationMs: 0);
      expect(finished, isNotNull);
      expect(finished!.pausedAtUtc, isNull);
      expect(finished.pauseIntervals, hasLength(1));
      expect(finished.pauseIntervals.single.startedAtUtc, pausedAt);
      expect(finished.pauseIntervals.single.endedAtUtc, greaterThan(pausedAt));
      expect(
        finished.pauseIntervals.single.durationMs,
        finished.pausedTotalMs,
      );

      notifier.dispose();
    });
  });
}
