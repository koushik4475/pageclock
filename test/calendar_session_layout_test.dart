import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/format/formatters.dart';
import 'package:pageclock/core/settings/app_settings.dart';
import 'package:pageclock/features/calendar/calendar_screen.dart';

ReadingSession _session({
  required String id,
  required String subject,
  required DateTime start,
  required DateTime end,
  required int offsetMinutes,
  String? note,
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
    note: note,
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
        note: 'Compact note hidden',
      ),
      _session(
        id: 'tiny',
        subject: 'Tiny',
        start: at(12),
        end: at(12, 5),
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
    final tinyCard = find.byKey(const ValueKey('calendar-session-tiny-720.000'));

    expect(firstCard, findsOneWidget);
    expect(secondCard, findsOneWidget);
    expect(adjacentCard, findsOneWidget);
    expect(tinyCard, findsOneWidget);

    final firstRect = tester.getRect(firstCard);
    final secondRect = tester.getRect(secondCard);
    final firstWidth = firstRect.width;
    final secondWidth = secondRect.width;
    final adjacentWidth = tester.getSize(adjacentCard).width;

    expect(firstWidth, closeTo(secondWidth, 0.1));
    expect(firstRect.right, lessThan(secondRect.left));
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Compact note hidden'), findsNothing);
    expect(find.text('Tiny'), findsNothing);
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

  testWidgets('paused calendar intervals keep active totals and compact labels',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final preferences = await SharedPreferences.getInstance();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final startLocal = DateTime(today.year, today.month, today.day, 10);
    final pauseStartLocal = startLocal.add(const Duration(minutes: 15));
    final pauseEndLocal = startLocal.add(const Duration(minutes: 45));
    final endLocal = startLocal.add(const Duration(hours: 1));
    final start = startLocal.toUtc().millisecondsSinceEpoch;
    final pauseStart = pauseStartLocal.toUtc().millisecondsSinceEpoch;
    final pauseEnd = pauseEndLocal.toUtc().millisecondsSinceEpoch;
    final end = endLocal.toUtc().millisecondsSinceEpoch;
    final session = ReadingSession(
      id: 'calendar-pause-short-blocks',
      startedAtUtc: start,
      endedAtUtc: end,
      pausedTotalMs: 30 * 60000,
      durationMs: 30 * 60000,
      tzOffsetMin: startLocal.timeZoneOffset.inMinutes,
      subjectId: 'Study',
      note: 'A note hidden from compact blocks',
      pauseIntervals: [
        PauseInterval(startedAtUtc: pauseStart, endedAtUtc: pauseEnd),
      ],
      createdAt: start,
      updatedAt: end,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(preferences),
        ],
        child: MaterialApp(home: CalendarScreen(sessions: [session])),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('30:00'), findsOneWidget);
    expect(find.text('Study'), findsWidgets);
    expect(find.text('A note hidden from compact blocks'), findsNothing);
    final layoutException = tester.takeException();
    expect(
      layoutException,
      isNull,
      reason: layoutException is FlutterError
          ? layoutException.toStringDeep()
          : '$layoutException',
    );
  });
  testWidgets('calendar date picker jumps directly to another day', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final preferences = await SharedPreferences.getInstance();
    final now = DateTime.now();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(preferences),
        ],
        child: MaterialApp(
          home: CalendarScreen(sessions: const []),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('calendar-date-picker')));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);

    // The first day of the displayed month is always a valid date and avoids
    // relying on the CI machine's current day.
    await tester.tap(find.text('1').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    final expected = AppFormatters.formatDate(
      DateTime(now.year, now.month, 1),
      'YYYY-MM-DD',
    ).toUpperCase();
    final selectedDate = tester.widget<Text>(
      find.byKey(const ValueKey('calendar-selected-date')),
    );
    expect(selectedDate.data, expected);
  });

}