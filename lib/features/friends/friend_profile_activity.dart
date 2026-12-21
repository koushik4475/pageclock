/// Aggregated, privacy-safe activity shown on an accepted friend's profile.
class FriendWeeklyActivity {
  const FriendWeeklyActivity({
    required this.focusMinutes,
    required this.sessionCount,
    required this.activeDays,
  });

  final int focusMinutes;
  final int sessionCount;
  final int activeDays;

  factory FriendWeeklyActivity.fromJson(Map<String, dynamic> json) {
    final days = _safeNonNegativeInt(json['active_days']);
    return FriendWeeklyActivity(
      focusMinutes: _safeNonNegativeInt(json['focus_minutes']),
      sessionCount: _safeNonNegativeInt(json['session_count']),
      activeDays: days > 7 ? 7 : days,
    );
  }

  String get focusTimeLabel {
    if (focusMinutes < 60) return '${focusMinutes}m';
    final hours = focusMinutes ~/ 60;
    final minutes = focusMinutes % 60;
    return minutes == 0 ? '${hours}h' : '${hours}h ${minutes}m';
  }
}

int _safeNonNegativeInt(dynamic value) {
  final parsed = value is int ? value : int.tryParse(value?.toString() ?? '');
  if (parsed == null || parsed < 0) return 0;
  return parsed;
}
