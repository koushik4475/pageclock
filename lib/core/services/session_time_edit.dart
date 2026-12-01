import '../models/reading_session.dart';

/// Safely applies exact local start/end times to a completed, unpaused entry.
///
/// PageClock stores timestamps as UTC epoch milliseconds and keeps the offset
/// observed at the start of the session for display/reporting compatibility.
/// Paused entries are deliberately excluded until their pause intervals can be
/// shifted without losing legacy, unlocated pause time.
class SessionTimeEdit {
  const SessionTimeEdit._();

  static const int maxActiveDurationMs = Duration(days: 1).inMilliseconds;

  static ReadingSession apply({
    required ReadingSession session,
    required DateTime startLocal,
    required DateTime endLocal,
    required int updatedAtUtc,
  }) {
    if (session.endedAtUtc == null) {
      throw StateError('A running or paused session cannot be edited as a time range.');
    }
    if (session.pausedTotalMs != 0 || session.pauseIntervals.isNotEmpty) {
      throw StateError(
        'Exact time editing is unavailable for sessions with recorded pauses.',
      );
    }

    final startUtc = startLocal.toUtc().millisecondsSinceEpoch;
    final endUtc = endLocal.toUtc().millisecondsSinceEpoch;
    final durationMs = endUtc - startUtc;

    if (durationMs <= 0) {
      throw FormatException('End time must be after start time.');
    }
    if (durationMs > maxActiveDurationMs) {
      throw FormatException('An entry cannot exceed 24 hours.');
    }

    return session.copyWith(
      startedAtUtc: startUtc,
      endedAtUtc: endUtc,
      durationMs: durationMs,
      tzOffsetMin: startLocal.timeZoneOffset.inMinutes,
      updatedAt: updatedAtUtc,
    );
  }
}
