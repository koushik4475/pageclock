import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../../../core/engine/stopwatch_engine.dart';
import '../../../core/settings/app_settings.dart';
import '../../../core/theme/theme_provider.dart';
import 'clock_face.dart';

/// Apple Mac Retro Flip Clock & Fullscreen Focus Countdown Screen (Fliqlo Screensaver Style)
/// Matches Toggl Track & Apple StandBy aesthetic:
/// - True OLED deep pitch black backdrop (#000000 / #0A0A0A)
/// - Twin realistic matte-black flip plates (#141416 / #17171A) with soft bevel & center dividing slit
/// - Bold, high-contrast, rounded retro typography (e.g. 24 : 56 or 09 : 41)
/// - AM / PM / FOCUS indicator badge
/// - Authentic horizontal dividing slit and side hinge notches
/// - Minimalist calm controls: Pause/Resume, Stop, Toggle Mode (Countdown vs Mac Clock), Wakelock, and Close
class AppleMacFlipClockScreen extends ConsumerStatefulWidget {
  final int? targetMinutes;
  final String description;
  final String projectName;
  final bool isSpecial1;
  final bool isBreak;
  final String? breakLabel;
  final int Function()? getBreakRemainingMs;
  final bool Function()? isBreakRunning;
  final VoidCallback? onSkipBreak;
  final Future<bool> Function(BuildContext context)? onStop;
  final VoidCallback? onTogglePlay;

  const AppleMacFlipClockScreen({
    super.key,
    this.targetMinutes,
    this.description = '',
    this.projectName = 'General Focus',
    this.isSpecial1 = false,
    this.isBreak = false,
    this.breakLabel,
    this.getBreakRemainingMs,
    this.isBreakRunning,
    this.onSkipBreak,
    this.onStop,
    this.onTogglePlay,
  });

  @override
  ConsumerState<AppleMacFlipClockScreen> createState() => _AppleMacFlipClockScreenState();
}

class _AppleMacFlipClockScreenState extends ConsumerState<AppleMacFlipClockScreen> {
  bool _showWallClock = false; // Toggle between Focus Countdown and Live Mac Standby Clock
  late bool _usePastelBackdrop;
  bool _wakelockActive = true;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _usePastelBackdrop = widget.isSpecial1;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    // Keep screen awake while in fullscreen flip clock
    WakelockPlus.enable().catchError((_) {});

    _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    WakelockPlus.disable().catchError((_) {});
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _toggleWakelock() {
    setState(() => _wakelockActive = !_wakelockActive);
    if (_wakelockActive) {
      WakelockPlus.enable().catchError((_) {});
    } else {
      WakelockPlus.disable().catchError((_) {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final stopwatchState = ref.watch(stopwatchEngineProvider);
    final stopwatchNotifier = ref.read(stopwatchEngineProvider.notifier);

    final colorScheme = Theme.of(context).colorScheme;
    final isOledBackdrop = widget.isSpecial1 && !_usePastelBackdrop;
    final isDark = Theme.of(context).brightness == Brightness.dark || isOledBackdrop;
    final backgroundColor =
        isOledBackdrop ? Colors.black : Theme.of(context).scaffoldBackgroundColor;
    final surfaceColor = isOledBackdrop
        ? const Color(0xFF141416)
        : colorScheme.surface.withValues(alpha: _usePastelBackdrop ? 0.92 : 1.0);
    final borderColor = isOledBackdrop
        ? const Color(0xFF2E2E34)
        : colorScheme.outline.withValues(alpha: 0.45);
    final primaryTextColor = isOledBackdrop ? Colors.white : colorScheme.onSurface;
    final mutedTextColor =
        isOledBackdrop ? Colors.white70 : colorScheme.onSurfaceVariant;
    final controlAccent =
        isOledBackdrop ? const Color(0xFF60A5FA) : colorScheme.primary;
    final controlError =
        isOledBackdrop ? const Color(0xFFFCA5A5) : colorScheme.error;
    final controlErrorBorder =
        isOledBackdrop ? const Color(0xFFEF4444).withValues(alpha: 0.65) : colorScheme.error.withValues(alpha: 0.4);
    final now = DateTime.now();
    final viewport = MediaQuery.sizeOf(context);
    final isCompactHeight = viewport.height < 480;

    final elapsedMs = stopwatchState.elapsedMs;

    // Time calculations
    String leftVal;
    String rightVal;
    String? subBadge;

    if (_showWallClock) {
      // 12-hour or 24-hour Desk Standby Flip Clock
      int hour = now.hour;
      final isPm = hour >= 12;
      subBadge = isPm ? 'PM' : 'AM';

      if (!settings.use24HourClock) {
        hour = hour % 12;
        if (hour == 0) hour = 12;
      }
      leftVal = hour.toString().padLeft(2, '0');
      rightVal = now.minute.toString().padLeft(2, '0');
    } else if (widget.isBreak && widget.getBreakRemainingMs != null) {
      final remMs = widget.getBreakRemainingMs!().clamp(0, 86400000);
      final totalSec = remMs ~/ 1000;
      final m = totalSec ~/ 60;
      final s = totalSec % 60;
      subBadge = widget.breakLabel ?? 'BREAK';
      leftVal = m.toString().padLeft(2, '0');
      rightVal = s.toString().padLeft(2, '0');
    } else if (widget.targetMinutes != null) {
      // Focus Countdown Mode (Target - Elapsed) or Overtime if past target
      final targetMs = widget.targetMinutes! * 60 * 1000;
      final remainingMs = targetMs - elapsedMs;

      if (remainingMs >= 0) {
        subBadge = 'FOCUS';
        final totalSec = remainingMs ~/ 1000;
        final m = totalSec ~/ 60;
        final s = totalSec % 60;
        leftVal = m.toString().padLeft(2, '0');
        rightVal = s.toString().padLeft(2, '0');
      } else {
        subBadge = 'OVERTIME';
        final overtimeSec = (-remainingMs) ~/ 1000;
        final m = overtimeSec ~/ 60;
        final s = overtimeSec % 60;
        leftVal = '+${m.toString().padLeft(2, '0')}';
        rightVal = s.toString().padLeft(2, '0');
      }
    } else {
      // Stopwatch Mode (Counting Up)
      subBadge = 'STOPWATCH';
      final totalSec = elapsedMs ~/ 1000;
      final hours = totalSec ~/ 3600;
      final minutes = (totalSec % 3600) ~/ 60;
      final seconds = totalSec % 60;
      if (hours > 0) {
        leftVal = hours.toString().padLeft(2, '0');
        rightVal = minutes.toString().padLeft(2, '0');
      } else {
        leftVal = minutes.toString().padLeft(2, '0');
        rightVal = seconds.toString().padLeft(2, '0');
      }
    }

    final isRunning = widget.isBreak
        ? (widget.isBreakRunning?.call() ?? false)
        : stopwatchState.isRunning;
    final isPaused = !widget.isBreak && stopwatchState.isPaused;

    return Scaffold(
      backgroundColor: backgroundColor,
      body: Stack(
        children: [
          // Ambient Waves if pastel enabled
          if (_usePastelBackdrop)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 200,
              child: CustomPaint(
                painter: Special1WavesPainter(),
              ),
            ),

          // Foreground layout: Top Bar, Centered Scrollable Clock, Bottom Controls
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    isCompactHeight ? 12 : 18,
                    isCompactHeight ? 4 : 8,
                    isCompactHeight ? 12 : 18,
                    isCompactHeight ? 2 : 8,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      runAlignment: WrapAlignment.start,
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        Material(
                          color: surfaceColor,
                          shape: CircleBorder(side: BorderSide(color: borderColor)),
                          child: IconButton(
                            icon: Icon(
                              Icons.close_rounded,
                              color: primaryTextColor,
                              size: 22,
                            ),
                            tooltip: 'Exit fullscreen',
                            onPressed: () => Navigator.pop(context),
                          ),
                        ),
                        Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            // Screen awake toggle
                            Material(
                              color: surfaceColor,
                              shape: CircleBorder(side: BorderSide(color: borderColor)),
                              child: IconButton(
                                icon: Icon(
                                  _wakelockActive
                                      ? Icons.wb_sunny_rounded
                                      : Icons.bedtime_outlined,
                                  color: _wakelockActive
                                      ? controlAccent
                                      : mutedTextColor,
                                  size: 19,
                                ),
                                tooltip: _wakelockActive
                                    ? 'Keep screen awake: ON'
                                    : 'Keep screen awake: OFF',
                                onPressed: _toggleWakelock,
                              ),
                            ),

                            // Backdrop theme switcher if in special1
                            if (widget.isSpecial1)
                              Material(
                                color: surfaceColor,
                                shape: CircleBorder(side: BorderSide(color: borderColor)),
                                child: IconButton(
                                  icon: Icon(
                                    _usePastelBackdrop
                                        ? Icons.dark_mode_outlined
                                        : Icons.palette_outlined,
                                    color: primaryTextColor,
                                    size: 19,
                                  ),
                                  tooltip: _usePastelBackdrop
                                      ? 'Switch to OLED Black'
                                      : 'Switch to Pastel',
                                  onPressed: () => setState(
                                    () => _usePastelBackdrop = !_usePastelBackdrop,
                                  ),
                                ),
                              ),

                            // Mode Switcher: Focus Countdown / Break / Stopwatch ⇄ Wall Clock
                            InkWell(
                              onTap: () => setState(() => _showWallClock = !_showWallClock),
                              borderRadius: BorderRadius.circular(20),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                decoration: BoxDecoration(
                                  color: surfaceColor,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: borderColor,
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _showWallClock
                                          ? (widget.targetMinutes != null || widget.isBreak
                                              ? Icons.hourglass_empty_rounded
                                              : Icons.timer_outlined)
                                          : Icons.access_time_rounded,
                                      size: 14,
                                      color: controlAccent,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      _showWallClock
                                          ? (widget.isBreak
                                              ? 'Break Timer'
                                              : (widget.targetMinutes != null
                                                  ? 'Focus Timer'
                                                  : 'Stopwatch'))
                                          : 'Wall Clock',
                                      style: TextStyle(
                                        color: primaryTextColor,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),

                // Center: responsive Clock Studio face (never stretches excessively on desktop
                // and scales smoothly on compact landscape phones!).
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, area) {
                      final showLabel = !_showWallClock &&
                          (widget.description.isNotEmpty || widget.projectName.isNotEmpty);
                      final maxClockHeight =
                          (area.maxHeight - (showLabel ? 56 : 16)).clamp(120.0, 560.0);
                      return Center(
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: isCompactHeight ? 16 : 20,
                            vertical: isCompactHeight ? 4 : 12,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: 680,
                                  maxHeight: maxClockHeight,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: SizedBox(
                                    width: viewport.width < 680
                                        ? (viewport.width - 40).clamp(240.0, 640.0)
                                        : 640,
                                    child: ClockFaceView(
                                      styleId: settings.clockStyleId,
                                      leftText: leftVal,
                                      rightText: rightVal,
                                      secondsText: now.second.toString().padLeft(2, '0'),
                                      badge: subBadge,
                                      accentColor: ClockFaceView.colorFromHex(settings.clockAccentColor),
                                      showSeconds: settings.clockShowSeconds && _showWallClock,
                                      showDate: settings.clockShowDate && _showWallClock,
                                      date: now,
                                      isDark: isDark,
                                    ),
                                  ),
                                ),
                              ),
                              if (showLabel) ...[
                                SizedBox(height: isCompactHeight ? 8 : 18),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: surfaceColor,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(color: borderColor),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: controlAccent,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          widget.description.isNotEmpty
                                              ? widget.description
                                              : widget.projectName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: primaryTextColor,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),

                // Bottom Calm Controls: Pause / Resume and Stop (or Skip Break)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    isCompactHeight ? 6 : 12,
                    16,
                    isCompactHeight ? 10 : 20,
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) => Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth,
                        ),
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 12,
                          runSpacing: 12,
                          children: [
                  // Play / Pause Button
                  InkWell(
                    onTap: () {
                      if (widget.onTogglePlay != null) {
                        widget.onTogglePlay!();
                      } else {
                        if (isRunning) {
                          stopwatchNotifier.pause();
                        } else if (isPaused) {
                          stopwatchNotifier.resume();
                        } else {
                          stopwatchNotifier.start(
                            subjectId: widget.projectName,
                            note: widget.description,
                          );
                        }
                      }
                    },
                    borderRadius: BorderRadius.circular(30),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                      decoration: BoxDecoration(
                        color: surfaceColor,
                        borderRadius: BorderRadius.circular(30),
                        border: Border.all(
                          color: borderColor,
                          width: 1,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.14),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isRunning ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            size: 18,
                            color: primaryTextColor,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            isRunning ? 'Pause' : (isPaused ? 'Resume' : 'Start'),
                            style: TextStyle(
                              color: primaryTextColor,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  if (widget.isBreak && widget.onSkipBreak != null) ...[
                    InkWell(
                      onTap: () {
                        widget.onSkipBreak!();
                        if (mounted) Navigator.maybePop(context);
                      },
                      borderRadius: BorderRadius.circular(30),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        decoration: BoxDecoration(
                          color: surfaceColor,
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(color: borderColor, width: 1),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.skip_next_rounded, size: 18, color: controlAccent),
                            const SizedBox(width: 6),
                            Text(
                              'Skip break',
                              style: TextStyle(
                                color: primaryTextColor,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ] else if (isRunning || isPaused) ...[
                    // Stop Button
                    InkWell(
                      onTap: () async {
                        final minDurationMs =
                            ref.read(settingsProvider).minSessionSeconds * 1000;
                        bool shouldClose;
                        if (widget.onStop != null) {
                          shouldClose = await widget.onStop!(context);
                        } else {
                          final state = ref.read(stopwatchEngineProvider);
                          if (state.elapsedMs < minDurationMs) {
                            final decision = await showDialog<bool>(
                              context: context,
                              builder: (dialogContext) => AlertDialog(
                                title: const Text('Short session'),
                                content: const Text(
                                  'Save this short session or discard it?',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, null),
                                    child: const Text('Continue'),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, false),
                                    child: const Text('Discard'),
                                  ),
                                  FilledButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, true),
                                    child: const Text('Save anyway'),
                                  ),
                                ],
                              ),
                            );
                            if (decision == null || !mounted) return;
                            if (decision) {
                              await stopwatchNotifier.stop(
                                minSessionDurationMs: minDurationMs,
                                forceSave: true,
                              );
                            } else {
                              await stopwatchNotifier.cancel();
                            }
                          } else {
                            await stopwatchNotifier.stop(
                              minSessionDurationMs: minDurationMs,
                            );
                          }
                          shouldClose = true;
                        }
                        if (shouldClose && mounted) {
                          Navigator.maybePop(context);
                        }
                      },
                      borderRadius: BorderRadius.circular(30),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        decoration: BoxDecoration(
                          color: controlError.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(
                            color: controlErrorBorder,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.stop_rounded, size: 18, color: controlError),
                            const SizedBox(width: 6),
                            Text(
                              'Stop',
                              style: TextStyle(
                                color: controlError,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

}
