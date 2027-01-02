import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../../../core/engine/stopwatch_engine.dart';
import '../../../core/services/ambient_sound_service.dart';
import '../../../core/settings/app_settings.dart';
import '../../../core/theme/theme_provider.dart';
import 'clock_face.dart';

/// Live Pomodoro & Focus state snapshot passed to [AppleMacFlipClockScreen]
/// via [ValueListenable] so Focus <-> Break <-> Flow Overtime transitions
/// update in real time inside fullscreen mode.
class FullscreenPomodoroState {
  final bool isBreak;
  final String breakLabel;
  final int? targetMinutes;
  final int breakRemainingMs;
  final int completedSessions;
  final int sessionsPerLongBreak;
  final bool isFlowOvertime;
  final String? description;
  final String? projectName;

  const FullscreenPomodoroState({
    this.isBreak = false,
    this.breakLabel = 'SHORT BREAK',
    this.targetMinutes = 25,
    this.breakRemainingMs = 0,
    this.completedSessions = 0,
    this.sessionsPerLongBreak = 4,
    this.isFlowOvertime = false,
    this.description,
    this.projectName,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FullscreenPomodoroState &&
          isBreak == other.isBreak &&
          breakLabel == other.breakLabel &&
          targetMinutes == other.targetMinutes &&
          breakRemainingMs == other.breakRemainingMs &&
          completedSessions == other.completedSessions &&
          sessionsPerLongBreak == other.sessionsPerLongBreak &&
          isFlowOvertime == other.isFlowOvertime &&
          description == other.description &&
          projectName == other.projectName;

  @override
  int get hashCode => Object.hash(
        isBreak,
        breakLabel,
        targetMinutes,
        breakRemainingMs,
        completedSessions,
        sessionsPerLongBreak,
        isFlowOvertime,
        description,
        projectName,
      );
}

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
  final Future<void> Function()? onSkipBreak;
  final Future<bool> Function(BuildContext context)? onStop;
  final VoidCallback? onTogglePlay;
  final ValueListenable<FullscreenPomodoroState>? stateListenable;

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
    this.stateListenable,
  });

  @override
  ConsumerState<AppleMacFlipClockScreen> createState() =>
      _AppleMacFlipClockScreenState();
}

class _AppleMacFlipClockScreenState
    extends ConsumerState<AppleMacFlipClockScreen> {
  static const List<Offset> _oledShiftOffsets = <Offset>[
    Offset.zero,
    Offset(4, 0),
    Offset(4, 4),
    Offset(-4, 4),
    Offset(-4, -4),
    Offset(0, -4),
  ];

  bool _showWallClock = false;
  late bool _usePastelBackdrop;
  bool _useOledBlack = false;
  bool _isDimmed = false;
  bool _controlsVisible = true;
  bool _showControlsHint = true;
  bool _wakelockActive = true;
  String? _ambientTrack;
  int _oledShiftIndex = 0;

  final AmbientSoundService _ambientSoundService = AmbientSoundService();
  Timer? _ticker;
  Timer? _oledShiftTimer;
  Timer? _autoHideTimer;
  Timer? _hintTimer;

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

    _oledShiftTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted) {
        setState(() {
          _oledShiftIndex = (_oledShiftIndex + 1) % _oledShiftOffsets.length;
        });
      }
    });

    _hintTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _showControlsHint = false);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _oledShiftTimer?.cancel();
    _autoHideTimer?.cancel();
    _hintTimer?.cancel();
    _ambientSoundService.dispose();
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

  void _syncAutoHide(bool isRunning) {
    if (isRunning && _controlsVisible) {
      _autoHideTimer ??= Timer(const Duration(seconds: 4), () {
        _autoHideTimer = null;
        if (mounted) {
          setState(() => _controlsVisible = false);
        }
      });
    } else {
      _autoHideTimer?.cancel();
      _autoHideTimer = null;
    }
  }

  void _resetAutoHide(bool isRunning) {
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    _syncAutoHide(isRunning);
  }

  void _handleScreenTap(bool isRunning) {
    setState(() {
      _controlsVisible = !_controlsVisible;
      _showControlsHint = false;
    });
    _resetAutoHide(isRunning);
  }

  Future<void> _selectAmbientTrack(String? track, bool isRunning) async {
    setState(() => _ambientTrack = track);
    if (track == null) {
      await _ambientSoundService.stop();
    } else {
      await _ambientSoundService.start(track);
    }
    _resetAutoHide(isRunning);
  }

  String _ambientLabel(String? track) => switch (track) {
        'rain' => 'Rain',
        'forest' => 'Forest',
        'ocean' => 'Ocean',
        _ => 'Off',
      };

  @override
  Widget build(BuildContext context) {
    final listenable = widget.stateListenable;
    if (listenable != null) {
      return ValueListenableBuilder<FullscreenPomodoroState>(
        valueListenable: listenable,
        builder: (context, liveState, _) => _buildScreen(context, liveState),
      );
    }
    return _buildScreen(context, null);
  }

  Widget _buildScreen(
    BuildContext context,
    FullscreenPomodoroState? liveState,
  ) {
    final settings = ref.watch(settingsProvider);
    final stopwatchState = ref.watch(stopwatchEngineProvider);
    final stopwatchNotifier = ref.read(stopwatchEngineProvider.notifier);

    final effectiveIsBreak = liveState?.isBreak ?? widget.isBreak;
    final effectiveBreakLabel =
        liveState?.breakLabel ?? widget.breakLabel ?? 'SHORT BREAK';
    final effectiveTargetMinutes =
        liveState != null ? liveState.targetMinutes : widget.targetMinutes;
    final effectiveBreakRemainingMs = liveState != null
        ? liveState.breakRemainingMs
        : (widget.getBreakRemainingMs?.call() ?? 0);
    final effectiveCompletedSessions = liveState?.completedSessions ?? 0;
    final effectiveSessionsPerLongBreak =
        liveState?.sessionsPerLongBreak ?? settings.pomodoroLongBreakInterval;
    final effectiveIsFlowOvertime = liveState?.isFlowOvertime ?? false;
    final effectiveDescription =
        liveState?.description ?? widget.description;
    final effectiveProjectName =
        liveState?.projectName ?? widget.projectName;

    final colorScheme = Theme.of(context).colorScheme;
    final isOledBackdrop =
        _useOledBlack || (widget.isSpecial1 && !_usePastelBackdrop);
    final showPastelWaves = _usePastelBackdrop && !_useOledBlack;
    final isDark =
        Theme.of(context).brightness == Brightness.dark || isOledBackdrop;
    final backgroundColor = isOledBackdrop
        ? Colors.black
        : Theme.of(context).scaffoldBackgroundColor;
    final surfaceColor = isOledBackdrop
        ? const Color(0xFF141416)
        : colorScheme.surface.withValues(alpha: showPastelWaves ? 0.94 : 1.0);
    final borderColor = isOledBackdrop
        ? const Color(0xFF2E2E34)
        : colorScheme.outline.withValues(alpha: 0.45);
    final primaryTextColor =
        isOledBackdrop ? Colors.white : colorScheme.onSurface;
    final mutedTextColor =
        isOledBackdrop ? Colors.white70 : colorScheme.onSurfaceVariant;
    final controlAccent =
        isOledBackdrop ? const Color(0xFF60A5FA) : colorScheme.primary;
    final controlError =
        isOledBackdrop ? const Color(0xFFFCA5A5) : colorScheme.error;
    final controlErrorBorder = isOledBackdrop
        ? const Color(0xFFEF4444).withValues(alpha: 0.75)
        : colorScheme.error.withValues(alpha: 0.55);
    final stopBgColor = isOledBackdrop
        ? const Color(0xFF2C1216)
        : Color.alphaBlend(
            controlError.withValues(alpha: 0.16),
            isDark ? const Color(0xFF1E1E24) : Colors.white,
          );

    final now = DateTime.now();
    final viewport = MediaQuery.sizeOf(context);
    final isCompactHeight = viewport.height < 480;
    final elapsedMs = stopwatchState.elapsedMs;

    // Time calculations
    String leftVal;
    String rightVal;
    String? subBadge;

    if (_showWallClock) {
      int hour = now.hour;
      final isPm = hour >= 12;
      subBadge = isPm ? 'PM' : 'AM';

      if (!settings.use24HourClock) {
        hour = hour % 12;
        if (hour == 0) hour = 12;
      }
      leftVal = hour.toString().padLeft(2, '0');
      rightVal = now.minute.toString().padLeft(2, '0');
    } else if (effectiveIsBreak) {
      final remMs = effectiveBreakRemainingMs.clamp(0, 86400000);
      final totalSec = remMs ~/ 1000;
      final m = totalSec ~/ 60;
      final s = totalSec % 60;
      subBadge = effectiveBreakLabel;
      leftVal = m.toString().padLeft(2, '0');
      rightVal = s.toString().padLeft(2, '0');
    } else if (effectiveTargetMinutes != null) {
      final targetMs = effectiveTargetMinutes * 60 * 1000;
      final remainingMs = targetMs - elapsedMs;

      if (remainingMs >= 0 && !effectiveIsFlowOvertime) {
        subBadge = 'FOCUS';
        final totalSec = remainingMs ~/ 1000;
        final m = totalSec ~/ 60;
        final s = totalSec % 60;
        leftVal = m.toString().padLeft(2, '0');
        rightVal = s.toString().padLeft(2, '0');
      } else {
        subBadge = effectiveIsFlowOvertime ? 'FLOW OVERTIME' : 'OVERTIME';
        final overtimeMs = remainingMs < 0 ? -remainingMs : elapsedMs - targetMs;
        final overtimeSec = (overtimeMs.clamp(0, 86400000)) ~/ 1000;
        final m = overtimeSec ~/ 60;
        final s = overtimeSec % 60;
        leftVal = '+${m.toString().padLeft(2, '0')}';
        rightVal = s.toString().padLeft(2, '0');
      }
    } else {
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

    final isRunning = effectiveIsBreak
        ? (widget.isBreakRunning?.call() ?? true)
        : stopwatchState.isRunning;
    final isPaused = !effectiveIsBreak && stopwatchState.isPaused;

    _syncAutoHide(isRunning);

    final showCycleIndicator = !_showWallClock &&
        (effectiveTargetMinutes != null || effectiveIsBreak) &&
        effectiveSessionsPerLongBreak > 0;
    final showLabel = !_showWallClock &&
        (effectiveDescription.isNotEmpty || effectiveProjectName.isNotEmpty);

    return Scaffold(
      backgroundColor: backgroundColor,
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => _handleScreenTap(isRunning),
        child: Stack(
          children: [
            // Ambient Waves if pastel enabled and OLED Black is off
            if (showPastelWaves)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 200,
                child: CustomPaint(
                  painter: Special1WavesPainter(),
                ),
              ),

            // Foreground layout: Top Bar, Centered Responsive Clock, Bottom Controls
            SafeArea(
              child: Column(
                children: [
                  IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 220),
                      child: Padding(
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
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              Material(
                                color: surfaceColor,
                                shape: CircleBorder(
                                  side: BorderSide(color: borderColor),
                                ),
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
                                    shape: CircleBorder(
                                      side: BorderSide(color: borderColor),
                                    ),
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
                                      onPressed: () {
                                        _toggleWakelock();
                                        _resetAutoHide(isRunning);
                                      },
                                    ),
                                  ),

                                  // Ambient soundscape selector
                                  PopupMenuButton<String?>(
                                    tooltip: 'Ambient soundscape',
                                    initialValue: _ambientTrack,
                                    onSelected: (track) =>
                                        _selectAmbientTrack(track, isRunning),
                                    itemBuilder: (context) => const [
                                      PopupMenuItem<String?>(
                                        value: null,
                                        child: Text('Off'),
                                      ),
                                      PopupMenuItem<String?>(
                                        value: 'rain',
                                        child: Text('Rain'),
                                      ),
                                      PopupMenuItem<String?>(
                                        value: 'forest',
                                        child: Text('Forest'),
                                      ),
                                      PopupMenuItem<String?>(
                                        value: 'ocean',
                                        child: Text('Ocean'),
                                      ),
                                    ],
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 8,
                                      ),
                                      decoration: BoxDecoration(
                                        color: surfaceColor,
                                        borderRadius: BorderRadius.circular(20),
                                        border: Border.all(color: borderColor),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            _ambientTrack == null
                                                ? Icons.volume_off_outlined
                                                : Icons.graphic_eq_rounded,
                                            size: 15,
                                            color: _ambientTrack == null
                                                ? mutedTextColor
                                                : controlAccent,
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            _ambientLabel(_ambientTrack),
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

                                  // Quick Dim toggle
                                  Material(
                                    color: surfaceColor,
                                    shape: CircleBorder(
                                      side: BorderSide(color: borderColor),
                                    ),
                                    child: IconButton(
                                      icon: Icon(
                                        _isDimmed
                                            ? Icons.brightness_2_rounded
                                            : Icons.brightness_4_outlined,
                                        color: _isDimmed
                                            ? controlAccent
                                            : primaryTextColor,
                                        size: 19,
                                      ),
                                      tooltip: _isDimmed
                                          ? 'Restore brightness'
                                          : 'Dim screen',
                                      onPressed: () {
                                        setState(() => _isDimmed = !_isDimmed);
                                        _resetAutoHide(isRunning);
                                      },
                                    ),
                                  ),

                                  // Universal OLED Black backdrop toggle
                                  Material(
                                    color: surfaceColor,
                                    shape: CircleBorder(
                                      side: BorderSide(color: borderColor),
                                    ),
                                    child: IconButton(
                                      icon: Icon(
                                        _useOledBlack
                                            ? Icons.contrast_rounded
                                            : Icons.dark_mode_outlined,
                                        color: _useOledBlack
                                            ? controlAccent
                                            : primaryTextColor,
                                        size: 19,
                                      ),
                                      tooltip: _useOledBlack
                                          ? 'OLED Black: ON'
                                          : 'OLED Black',
                                      onPressed: () {
                                        setState(
                                          () => _useOledBlack = !_useOledBlack,
                                        );
                                        _resetAutoHide(isRunning);
                                      },
                                    ),
                                  ),

                                  // Backdrop theme switcher if in special1
                                  if (widget.isSpecial1 && !_useOledBlack)
                                    Material(
                                      color: surfaceColor,
                                      shape: CircleBorder(
                                        side: BorderSide(color: borderColor),
                                      ),
                                      child: IconButton(
                                        icon: Icon(
                                          _usePastelBackdrop
                                              ? Icons.dark_mode_outlined
                                              : Icons.palette_outlined,
                                          color: primaryTextColor,
                                          size: 19,
                                        ),
                                        tooltip: _usePastelBackdrop
                                            ? 'Switch to Dark'
                                            : 'Switch to Pastel',
                                        onPressed: () {
                                          setState(
                                            () => _usePastelBackdrop =
                                                !_usePastelBackdrop,
                                          );
                                          _resetAutoHide(isRunning);
                                        },
                                      ),
                                    ),

                                  // Mode Switcher: Focus / Break / Stopwatch <-> Wall Clock
                                  InkWell(
                                    onTap: () {
                                      setState(
                                        () => _showWallClock = !_showWallClock,
                                      );
                                      _resetAutoHide(isRunning);
                                    },
                                    borderRadius: BorderRadius.circular(20),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 8,
                                      ),
                                      decoration: BoxDecoration(
                                        color: surfaceColor,
                                        borderRadius: BorderRadius.circular(20),
                                        border: Border.all(
                                          color: borderColor,
                                          width: 1,
                                        ),
                                      ),
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              _showWallClock
                                                  ? (effectiveTargetMinutes !=
                                                              null ||
                                                          effectiveIsBreak
                                                      ? Icons
                                                          .hourglass_empty_rounded
                                                      : Icons.timer_outlined)
                                                  : Icons.access_time_rounded,
                                              size: 14,
                                              color: controlAccent,
                                            ),
                                            const SizedBox(width: 6),
                                            Text(
                                              _showWallClock
                                                  ? (effectiveIsBreak
                                                      ? 'Break Timer'
                                                      : (effectiveTargetMinutes !=
                                                              null
                                                          ? 'Focus Timer'
                                                          : 'Stopwatch'))
                                                  : 'Wall Clock',
                                              maxLines: 1,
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
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Center: responsive Clock Studio face + cycle indicator + task pill
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, area) {
                        return Transform.translate(
                          offset: _oledShiftOffsets[_oledShiftIndex],
                          child: Center(
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: area.maxWidth,
                                maxHeight: area.maxHeight,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.center,
                                child: Padding(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: isCompactHeight ? 14 : 20,
                                    vertical: isCompactHeight ? 4 : 10,
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      SizedBox(
                                        width: viewport.width < 680
                                            ? (viewport.width - 40)
                                                .clamp(240.0, 640.0)
                                            : 640,
                                        child: ClockFaceView(
                                          styleId: settings.clockStyleId,
                                          leftText: leftVal,
                                          rightText: rightVal,
                                          secondsText: now.second
                                              .toString()
                                              .padLeft(2, '0'),
                                          badge: subBadge,
                                          accentColor: ClockFaceView.colorFromHex(
                                            settings.clockAccentColor,
                                          ),
                                          showSeconds:
                                              settings.clockShowSeconds &&
                                                  _showWallClock,
                                          showDate: settings.clockShowDate &&
                                              _showWallClock,
                                          date: now,
                                          isDark: isDark,
                                          useTimerValues: !_showWallClock,
                                        ),
                                      ),
                                      if (showCycleIndicator) ...[
                                        SizedBox(
                                          height: isCompactHeight ? 8 : 14,
                                        ),
                                        _buildCycleIndicator(
                                          completedSessions:
                                              effectiveCompletedSessions,
                                          sessionsPerLongBreak:
                                              effectiveSessionsPerLongBreak,
                                          isBreak: effectiveIsBreak,
                                          surfaceColor: surfaceColor,
                                          borderColor: borderColor,
                                          primaryTextColor: primaryTextColor,
                                          controlAccent: controlAccent,
                                        ),
                                      ],
                                      if (showLabel) ...[
                                        SizedBox(
                                          height: isCompactHeight ? 6 : 12,
                                        ),
                                        _buildTaskPill(
                                          label: effectiveDescription.isNotEmpty
                                              ? effectiveDescription
                                              : effectiveProjectName,
                                          maxWidth: viewport.width < 680
                                              ? (viewport.width - 48)
                                                  .clamp(220.0, 560.0)
                                              : 560,
                                          surfaceColor: surfaceColor,
                                          borderColor: borderColor,
                                          primaryTextColor: primaryTextColor,
                                          controlAccent: controlAccent,
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),

                  // Bottom Calm Controls: Pause / Resume and Stop (or Skip Break)
                  IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 220),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          16,
                          isCompactHeight ? 4 : 10,
                          16,
                          isCompactHeight ? 8 : 18,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_showControlsHint && !isCompactHeight)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    'Tap anywhere to show/hide controls',
                                    maxLines: 1,
                                    softWrap: false,
                                    style: TextStyle(
                                      color: mutedTextColor,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                            LayoutBuilder(
                              builder: (context, constraints) => Center(
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: constraints.maxWidth,
                                  ),
                                  child: Wrap(
                                    alignment: WrapAlignment.center,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    spacing: 12,
                                    runSpacing: 10,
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
                                                subjectId: effectiveProjectName,
                                                note: effectiveDescription,
                                              );
                                            }
                                          }
                                          _resetAutoHide(isRunning);
                                        },
                                        borderRadius: BorderRadius.circular(30),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 24,
                                            vertical: 12,
                                          ),
                                          decoration: BoxDecoration(
                                            color: surfaceColor,
                                            borderRadius:
                                                BorderRadius.circular(30),
                                            border: Border.all(
                                              color: borderColor,
                                              width: 1,
                                            ),
                                            boxShadow: [
                                              BoxShadow(
                                                color: Colors.black
                                                    .withValues(alpha: 0.14),
                                                blurRadius: 8,
                                                offset: const Offset(0, 2),
                                              ),
                                            ],
                                          ),
                                          child: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  isRunning
                                                      ? Icons.pause_rounded
                                                      : Icons.play_arrow_rounded,
                                                  size: 18,
                                                  color: primaryTextColor,
                                                ),
                                                const SizedBox(width: 8),
                                                Text(
                                                  isRunning
                                                      ? 'Pause'
                                                      : (isPaused
                                                          ? 'Resume'
                                                          : 'Start'),
                                                  maxLines: 1,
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
                                      ),

                                      if (effectiveIsBreak &&
                                          widget.onSkipBreak != null) ...[
                                        InkWell(
                                          onTap: () async {
                                            await widget.onSkipBreak?.call();
                                            if (widget.stateListenable ==
                                                    null &&
                                                mounted) {
                                              Navigator.maybePop(context);
                                            }
                                          },
                                          borderRadius:
                                              BorderRadius.circular(30),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 20,
                                              vertical: 12,
                                            ),
                                            decoration: BoxDecoration(
                                              color: surfaceColor,
                                              borderRadius:
                                                  BorderRadius.circular(30),
                                              border: Border.all(
                                                color: borderColor,
                                                width: 1,
                                              ),
                                            ),
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.skip_next_rounded,
                                                    size: 18,
                                                    color: controlAccent,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    'Skip break',
                                                    maxLines: 1,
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
                                        ),
                                      ] else if (isRunning || isPaused) ...[
                                        // Stop Button with opaque high-contrast background
                                        InkWell(
                                          onTap: () async {
                                            final minDurationMs = ref
                                                    .read(settingsProvider)
                                                    .minSessionSeconds *
                                                1000;
                                            bool shouldClose;
                                            if (widget.onStop != null) {
                                              shouldClose =
                                                  await widget.onStop!(context);
                                            } else {
                                              final state = ref.read(
                                                stopwatchEngineProvider,
                                              );
                                              if (state.elapsedMs <
                                                  minDurationMs) {
                                                final decision =
                                                    await showDialog<bool>(
                                                  context: context,
                                                  builder: (dialogContext) =>
                                                      AlertDialog(
                                                    title: const Text(
                                                      'Short session',
                                                    ),
                                                    content: const Text(
                                                      'Save this short session or discard it?',
                                                    ),
                                                    actions: [
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                          dialogContext,
                                                          null,
                                                        ),
                                                        child: const Text(
                                                          'Continue',
                                                        ),
                                                      ),
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                          dialogContext,
                                                          false,
                                                        ),
                                                        child: const Text(
                                                          'Discard',
                                                        ),
                                                      ),
                                                      FilledButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                          dialogContext,
                                                          true,
                                                        ),
                                                        child: const Text(
                                                          'Save anyway',
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                                if (decision == null ||
                                                    !mounted) {
                                                  return;
                                                }
                                                if (decision) {
                                                  await stopwatchNotifier.stop(
                                                    minSessionDurationMs:
                                                        minDurationMs,
                                                    forceSave: true,
                                                  );
                                                } else {
                                                  await stopwatchNotifier
                                                      .cancel();
                                                }
                                              } else {
                                                await stopwatchNotifier.stop(
                                                  minSessionDurationMs:
                                                      minDurationMs,
                                                );
                                              }
                                              shouldClose = true;
                                            }
                                            if (shouldClose && mounted) {
                                              Navigator.maybePop(context);
                                            }
                                          },
                                          borderRadius:
                                              BorderRadius.circular(30),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 20,
                                              vertical: 12,
                                            ),
                                            decoration: BoxDecoration(
                                              color: stopBgColor,
                                              borderRadius:
                                                  BorderRadius.circular(30),
                                              border: Border.all(
                                                color: controlErrorBorder,
                                                width: 1,
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.16),
                                                  blurRadius: 8,
                                                  offset: const Offset(0, 2),
                                                ),
                                              ],
                                            ),
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.stop_rounded,
                                                    size: 18,
                                                    color: controlError,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    'Stop',
                                                    maxLines: 1,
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
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Quick Dim scrim (non-blocking so controls remain tappable)
            if (_isDimmed)
              Positioned.fill(
                child: IgnorePointer(
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.45),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCycleIndicator({
    required int completedSessions,
    required int sessionsPerLongBreak,
    required bool isBreak,
    required Color surfaceColor,
    required Color borderColor,
    required Color primaryTextColor,
    required Color controlAccent,
  }) {
    final total = sessionsPerLongBreak.clamp(1, 12);
    final current = isBreak
        ? (completedSessions == 0
            ? 1
            : ((completedSessions - 1) % total) + 1)
        : (completedSessions % total) + 1;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: surfaceColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            isBreak ? 'Break • $current/$total' : 'Session $current/$total',
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              color: primaryTextColor,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 8),
          for (var i = 1; i <= total; i++) ...[
            Container(
              width: 7,
              height: 7,
              margin: EdgeInsets.only(left: i == 1 ? 0 : 4),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: i <= current
                    ? controlAccent
                    : primaryTextColor.withValues(alpha: 0.22),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTaskPill({
    required String label,
    required double maxWidth,
    required Color surfaceColor,
    required Color borderColor,
    required Color primaryTextColor,
    required Color controlAccent,
  }) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Container(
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
                label,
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
    );
  }
}
