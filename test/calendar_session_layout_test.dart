import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/settings/app_settings.dart';
import 'package:pageclock/features/calendar/calendar_screen.dart';

ReadingSession _session({
  required String id,
  required String subject,
  required DateTime start,
  required DateTime end,
  required int offsetMinutes,
}) {
  final startUtc = start.toUtc().millisecondsSinceEpoch;
  final endUtc = end.toUtc().millisecondsSinceEpoch;
  return ReadingSession(
    id: id,
    startedAtUtc: startUtc,
    endedAtUtc: endUtc,
    durationMs: endUtc - startUtc,
    tzOffsetMin: offsetMinutes,
    subjectId: subject,
    createdAt: startUtc,
    updatedAt: endUtc,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('overlapping sessions use separate lanes and adjacent sessions use full width',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final preferences = await SharedPreferences.getInstance();
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    final offsetMinutes = now.timeZoneOffset.inMinutes;

    DateTime at(int hour, [int minute = 0]) =>
        DateTime(day.year, day.month, day.day, hour, minute);

    final sessions = [
      _session(
        id: 'first',
        subject: 'Alpha',
        start: at(10),
        end: at(11),
        offsetMinutes: offsetMinutes,
      ),
      _session(
        id: 'second',
        subject: 'Beta',
        start: at(10, 15),
        end: at(10, 45),
        offsetMinutes: offsetMinutes,
      ),
      _session(
        id: 'adjacent',
        subject: 'Gamma',
        start: at(11),
        end: at(12),
        offsetMinutes: offsetMinutes,
      ),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(preferences),
        ],
        child: MaterialApp(
          home: CalendarScreen(sessions: sessions),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final firstCard = find.byKey(const ValueKey('calendar-session-first-600.000'));
    final secondCard = find.byKey(const ValueKey('calendar-session-second-615.000'));
    final adjacentCard = find.byKey(const ValueKey('calendar-session-adjacent-660.000'));

    expect(firstCard, findsOneWidget);
    expect(secondCard, findsOneWidget);
    expect(adjacentCard, findsOneWidget);

    final firstWidth = tester.getSize(firstCard).width;
    final secondWidth = tester.getSize(secondCard).width;
    final adjacentWidth = tester.getSize(adjacentCard).width;

    expect(firstWidth, closeTo(secondWidth, 0.1));
    expect(adjacentWidth, greaterThan(firstWidth * 1.8));
    final layoutException = tester.takeException();
    expect(
      layoutException,
      isNull,
      reason: layoutException is FlutterError
          ? layoutException.toStringDeep()
          : '$layoutException',
    );
  });
}
