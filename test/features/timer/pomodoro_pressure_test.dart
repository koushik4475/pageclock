import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pageclock/core/repository/session_repository.dart';
import 'package:pageclock/core/repository/subject_repository.dart';
import 'package:pageclock/core/settings/app_settings.dart';
import 'package:pageclock/features/timer/toggl_timer_screen.dart';
import 'package:pageclock/features/timer/widgets/clock_face.dart';
import 'package:pageclock/features/timer/widgets/fullscreen_ambient_focus_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('AppSettings round-trips pomodoroAutoStartNextFocus and pomodoroAllowOvertime', () {
    const initial = AppSettings();
    expect(initial.pomodoroAutoStartNextFocus, isFalse);
    expect(initial.pomodoroAllowOvertime, isFalse);

    final updated = initial.copyWith(
      pomodoroAutoStartNextFocus: true,
      pomodoroAllowOvertime: true,
    );
    expect(updated.pomodoroAutoStartNextFocus, isTrue);
    expect(updated.pomodoroAllowOvertime, isTrue);

    final json = updated.toJson();
    expect(json['pomodoroAutoStartNextFocus'], isTrue);
    expect(json['pomodoroAllowOvertime'], isTrue);

    final roundTripped = AppSettings.fromJson(json);
    expect(roundTripped.pomodoroAutoStartNextFocus, isTrue);
    expect(roundTripped.pomodoroAllowOvertime, isTrue);
  });

  testWidgets(
    'ClockFaceView with useTimerValues renders analog & binary without overflow at 320dp and 2.0x text scale',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final styleId in const ['analog', 'binary']) {
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2.0),
            ),
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 280,
                    child: ClockFaceView(
                      styleId: styleId,
                      leftText: '24',
                      rightText: '59',
                      secondsText: '42',
                      badge: 'FOCUS',
                      accentColor: const Color(0xFFF5A623),
                      showSeconds: false,
                      showDate: false,
                      date: DateTime(2027, 1, 1, 12, 0),
                      isDark: true,
                      useTimerValues: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'Overflow in $styleId');
      }
    },
  );

  testWidgets(
    'AppleMacFlipClockScreen updates live via stateListenable and renders at 320x360 with 2.0x text scale without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final preferences = await SharedPreferences.getInstance();
      final repository = InMemorySessionRepository();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(preferences),
          sessionRepositoryProvider.overrideWithValue(repository),
        ],
      );
      final notifier = ValueNotifier<FullscreenPomodoroState>(
        const FullscreenPomodoroState(
          isBreak: false,
          targetMinutes: 25,
          completedSessions: 1,
          sessionsPerLongBreak: 4,
          isFlowOvertime: false,
          description: 'Deep reading',
          projectName: 'Literature',
        ),
      );

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        notifier.dispose();
        container.dispose();
      });

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 360),
              textScaler: TextScaler.linear(2.0),
            ),
            child: MaterialApp(
              home: AppleMacFlipClockScreen(
                stateListenable: notifier,
                onSkipBreak: () async {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Session 2/4'), findsOneWidget);
      expect(find.text('FOCUS'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Transition to Break
      notifier.value = const FullscreenPomodoroState(
        isBreak: true,
        breakLabel: 'SHORT BREAK',
        targetMinutes: 25,
        breakRemainingMs: 300000,
        completedSessions: 2,
        sessionsPerLongBreak: 4,
        isFlowOvertime: false,
        description: 'Deep reading',
        projectName: 'Literature',
      );
      await tester.pump();
      expect(find.text('Break • 2/4'), findsOneWidget);
      expect(find.text('SHORT BREAK'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Transition to Flow Overtime
      notifier.value = const FullscreenPomodoroState(
        isBreak: false,
        targetMinutes: 25,
        completedSessions: 2,
        sessionsPerLongBreak: 4,
        isFlowOvertime: true,
        description: 'Deep reading',
        projectName: 'Literature',
      );
      await tester.pump();
      expect(find.text('Session 3/4'), findsOneWidget);
      expect(find.text('FLOW OVERTIME'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TogglTimerScreen renders List mode and Pomodoro mode at 320dp and 2.0x text scale without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final preferences = await SharedPreferences.getInstance();
      final repository = InMemorySessionRepository();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            subjectRepositoryProvider.overrideWith(
              (ref) => InMemorySubjectRepository(),
            ),
            sharedPreferencesProvider.overrideWithValue(preferences),
            sessionRepositoryProvider.overrideWithValue(repository),
          ],
          child: const MediaQuery(
            data: MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2.0),
            ),
            child: MaterialApp(home: TogglTimerScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Daily focus goal'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Pomodoro'));
      await tester.pumpAndSettle();
      expect(find.text('Session 1 of 4'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
