/// Time calculations for Pomodoro countdowns.
///
/// Deadlines are stored as UTC epoch milliseconds so wall-clock timezone
/// changes do not alter the remaining duration.
class PomodoroClock {
  const PomodoroClock._();

  static int deadlineAfter({
    required int nowUtcMs,
    required int remainingMs,
  }) => nowUtcMs + (remainingMs < 0 ? 0 : remainingMs);

  static int remaining({
    required int deadlineUtcMs,
    required int nowUtcMs,
    required int maximumMs,
  }) {
    // A malformed or stale duration must never make the UI display a
    // negative countdown. Treat non-positive limits as an exhausted timer.
    if (maximumMs <= 0) return 0;

    final value = deadlineUtcMs - nowUtcMs;
    if (value <= 0) return 0;
    return value > maximumMs ? maximumMs : value;
  }
}
