import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/repository/session_repository.dart';
import 'package:pageclock/core/repository/subject_repository.dart';
import 'package:pageclock/core/settings/app_settings.dart';
import 'package:pageclock/features/timer/toggl_timer_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('completed unpaused entry exposes exact start and end controls',
      (tester) async {
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    const durationMs = 30 * 60 * 1000;
    final session = ReadingSession(
      id: 'exact-time-entry',
      startedAtUtc: now - durationMs,
      endedAtUtc: now,
      durationMs: durationMs,
      tzOffsetMin: DateTime.now().timeZoneOffset.inMinutes,
      subjectId: 'Reading',
      note: 'Chapter 4',
      source: 'manual',
      createdAt: now - durationMs,
      updatedAt: now,
    );
    final repository = InMemorySessionRepository([session]);
    final preferences = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          subjectRepositoryProvider.overrideWith(
            (ref) => InMemorySubjectRepository(),
          ),
          sharedPreferencesProvider.overrideWithValue(preferences),
          sessionRepositoryProvider.overrideWithValue(repository),
        ],
        child: const MaterialApp(home: TogglTimerScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Entry actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit entry'));
    await tester.pumpAndSettle();

    for (final key in const [
      ValueKey('edit-entry-start-date'),
      ValueKey('edit-entry-start-time'),
      ValueKey('edit-entry-end-date'),
      ValueKey('edit-entry-end-time'),
    ]) {
      final control = tester.widget<OutlinedButton>(find.byKey(key));
      expect(control.onPressed, isNotNull);
    }

    expect(find.textContaining('Edit the exact local start and end times'), findsOneWidget);
  });
}
