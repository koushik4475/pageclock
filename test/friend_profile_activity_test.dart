import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/friends/friend_profile_activity.dart';

void main() {
  group('FriendWeeklyActivity', () {
    test('parses weekly aggregate values', () {
      final activity = FriendWeeklyActivity.fromJson({
        'focus_minutes': 95,
        'session_count': 4,
        'active_days': 3,
      });

      expect(activity.focusMinutes, 95);
      expect(activity.sessionCount, 4);
      expect(activity.activeDays, 3);
      expect(activity.focusTimeLabel, '1h 35m');
    });

    test('formats full hours and minute-only durations', () {
      expect(
        FriendWeeklyActivity.fromJson({
          'focus_minutes': 120,
          'session_count': 1,
          'active_days': 1,
        }).focusTimeLabel,
        '2h',
      );
      expect(
        FriendWeeklyActivity.fromJson({
          'focus_minutes': 35,
          'session_count': 1,
          'active_days': 1,
        }).focusTimeLabel,
        '35m',
      );
    });

    test('null values fail closed', () {
      final activity = FriendWeeklyActivity.fromJson({
        'focus_minutes': null,
        'session_count': null,
        'active_days': null,
      });

      expect(activity.focusMinutes, 0);
      expect(activity.sessionCount, 0);
      expect(activity.activeDays, 0);
      expect(activity.focusTimeLabel, '0m');
    });

    test('malformed, negative and out-of-range values fail closed', () {
      final activity = FriendWeeklyActivity.fromJson({
        'focus_minutes': -20,
        'session_count': 'not-a-number',
        'active_days': 99,
      });

      expect(activity.focusMinutes, 0);
      expect(activity.sessionCount, 0);
      expect(activity.activeDays, 7);
      expect(activity.focusTimeLabel, '0m');
    });
  });
}
