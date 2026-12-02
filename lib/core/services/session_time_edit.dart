import '../models/reading_session.dart';

/// Safely applies exact local start/end times to a completed, unpaused entry.
///
/// PageClock stores timestamps as UTC epoch milliseconds and keeps the offset
/// observed at the start of the session for display/reporting compatibility.
/// Paused entries are deliberately excluded until their pause intervals can be
/// shifted without losing legacy, unlocated pause time.
class SessionTimeEdit {
  const SessionTimeEdit._();

  static const int maxActiveDurationMs = 24 * 60 * 60 * 1000;

  /// Changes the active duration while keeping the original end and all
  /// recorded pause timestamps intact.
  ///
  /// Legacy sessions with unlocated pause totals remain editable: their
  /// existing [pausedTotalMs] is used to calculate the new start, while any
  /// known pause intervals must still fit entirely inside the new time range.
  static ReadingSession applyDuration({
    required ReadingSession session,
    required int durationMs,
    required int updatedAtUtc,
  }) {
    final endUtc = session.endedAtUtc;
    if (endUtc == null) {
      throw StateError('Stop this session before editing its duration.');
    }
    if (durationMs <= 0 || durationMs > maxActiveDurationMs) {
      throw FormatException('Enter a duration between 1 minute and 24 hours.');
    }
    if (session.pausedTotalMs < 0) {
      throw FormatException('The recorded pause duration is invalid.');
    }

    final startUtc = endUtc - session.pausedTotalMs - durationMs;
    if (startUtc >= endUtc) {
      throw FormatException('The resulting session time range is invalid.');
    }

    for (final pause in session.pauseIntervals) {
      if (pause.durationMs <= 0 ||
          pause.startedAtUtc < startUtc ||
          pause.endedAtUtc > endUtc) {
        throw FormatException(
          'This duration would move a recorded pause outside the session. '
          'Choose a longer duration to preserve its pause history.',
        );
      }
    }

    final startLocal = DateTime.fromMillisecondsSinceEpoch(startUtc);
    return session.copyWith(
      startedAtUtc: startUtc,
      durationMs: durationMs,
      tzOffsetMin: startLocal.timeZoneOffset.inMinutes,
      updatedAt: updatedAtUtc,
    );
  }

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
