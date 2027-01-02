import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/format/formatters.dart';
import '../../core/models/reading_session.dart';
import '../../core/repository/subject_repository.dart';
import '../../core/settings/app_settings.dart';
import '../../core/navigation/main_tab_navigation.dart';

/// 24-Hour Calendar Timeline Screen matching Toggl Track UI
/// Features:
/// 1. Top horizontal weekday strip (S M T W T F S) with current day highlighted
/// 2. Total tracked duration in top-right
/// 3. Vertical 24-hour timeline (12 am ... 11 pm)
/// 4. Current time glowing horizontal needle with live pulse indicator
/// 5. Colored time-slot session cards positioned at their exact start/end hours
class CalendarScreen extends ConsumerStatefulWidget {
  final List<ReadingSession> sessions;
  final VoidCallback? onStartFocus;

  const CalendarScreen({
    super.key,
    required this.sessions,
    this.onStartFocus,
  });

  @override
  ConsumerState<CalendarScreen> createState() => _CalendarScreenState();
}

class _CalendarSessionSegment {
  final ReadingSession session;
  final double top;
  final double height;
  final int durationMs;
  final int laneIndex;
  final int laneCount;

  const _CalendarSessionSegment({
    required this.session,
    required this.top,
    required this.height,
    required this.durationMs,
    this.laneIndex = 0,
    this.laneCount = 1,
  });
}

class _CalendarScreenState extends ConsumerState<CalendarScreen> {
  late DateTime _selectedDay;
  final ScrollController _scrollController = ScrollController();
  Timer? _clockRefreshTimer;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _selectedDay = DateTime(now.year, now.month, now.day);
    _clockRefreshTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });

    // Scroll to current hour on open
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final hour = DateTime.now().hour;
      final maxExtent = _scrollController.position.maxScrollExtent;
      final targetScroll = (hour * 60.0).clamp(0.0, maxExtent);
      _scrollController.animateTo(
        targetScroll,
        duration: const Duration(milliseconds: 600),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void dispose() {
    _clockRefreshTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final settings = ref.watch(settingsProvider);
    final weekStartDay = settings.weekStartDay;
    final allSubjects =
        ref.watch(allSubjectsProvider).valueOrNull ?? const [];

    Color? parseHexColor(String value) {
      final normalized = value.trim().replaceFirst('#', '');
      if (normalized.length != 6 && normalized.length != 8) return null;
      final parsed = int.tryParse(normalized, radix: 16);
      if (parsed == null) return null;
      return normalized.length == 6
          ? Color(0xFF000000 | parsed)
          : Color(parsed);
    }

    final subjectColorById = <String, Color>{};
    final subjectColorByLowerName = <String, Color>{};
    for (final subject in allSubjects) {
      final parsed = parseHexColor(subject.color);
      if (parsed == null) continue;
      subjectColorById[subject.id] = parsed;
      subjectColorByLowerName[subject.name.trim().toLowerCase()] = parsed;
    }

    Color colorForSession(ReadingSession session) {
      final id = session.subjectId?.trim();
      if (id != null && id.isNotEmpty) {
        final byId = subjectColorById[id];
        if (byId != null) return byId;
      }
      final byName =
          subjectColorByLowerName[session.subjectName.trim().toLowerCase()];
      return byName ?? colorScheme.primary;
    }

    // Split entries at local-day boundaries so overnight sessions appear
    // on both dates instead of producing a negative-height block.
    final dayStart = DateTime.utc(
      _selectedDay.year,
      _selectedDay.month,
      _selectedDay.day,
    );
    final dayEnd = dayStart.add(const Duration(days: 1));
    var daySegments = <_CalendarSessionSegment>[];
    for (final session in widget.sessions) {
      if (session.deletedAt != null || session.endedAtUtc == null) continue;
      final offset = Duration(minutes: session.tzOffsetMin);
      for (final interval in session.activeIntervals()) {
        final sessionStart = DateTime.fromMillisecondsSinceEpoch(
          interval.startUtc,
          isUtc: true,
        ).add(offset);
        final sessionEnd = DateTime.fromMillisecondsSinceEpoch(
          interval.endUtc,
          isUtc: true,
        ).add(offset);
        if (!sessionEnd.isAfter(dayStart) || !sessionStart.isBefore(dayEnd)) {
          continue;
        }
        final boundedStart =
            sessionStart.isBefore(dayStart) ? dayStart : sessionStart;
        final boundedEnd = sessionEnd.isAfter(dayEnd) ? dayEnd : sessionEnd;
        final segmentMs = boundedEnd.difference(boundedStart).inMilliseconds;
        if (segmentMs <= 0) continue;
        final top = boundedStart.difference(dayStart).inMilliseconds / 60000.0;
        final height = segmentMs / 60000.0;
        daySegments.add(
          _CalendarSessionSegment(
            session: session,
            top: top,
            height: height < 1 ? 1 : height,
            durationMs: segmentMs,
          ),
        );
      }
    }

    // Give concurrent sessions separate horizontal lanes instead of painting
    // every session over the same full-width rectangle.
    daySegments = _layoutOverlappingSegments(daySegments);

    // Calculate the time overlap (not the whole session) on this selected day.
    final totalMs = daySegments.fold<int>(
      0,
      (sum, segment) => sum + segment.durationMs,
    );
    final durationFormatted = AppFormatters.formatDuration(
      totalMs,
      format: settings.durationFormat,
    );

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        elevation: 0,
        title: Text(
          'Calendar',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
            color: colorScheme.onSurface,
          ),
        ),
        actions: [
          IconButton(
            icon: Icon(
              Icons.settings_outlined,
              color: colorScheme.onSurfaceVariant,
            ),
            tooltip: 'Settings',
            onPressed: () {
              ref.read(mainTabNavigationIndexProvider.notifier).state = 4;
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // Selected date row + Total time header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          AppFormatters.formatDate(_selectedDay, settings.dateFormat).toUpperCase(),
                          key: const ValueKey('calendar-selected-date'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1.2,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('calendar-date-picker'),
                        tooltip: 'Jump to date',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                        icon: Icon(
                          Icons.calendar_month_rounded,
                          size: 18,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        onPressed: _pickDate,
                      ),
                    ],
                  ),
                ),
                Text(
                  durationFormatted,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.5,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
          ),

          // Horizontal 7-Day Strip (Sun to Sat)
          _buildWeekdayStrip(today, weekStartDay, colorScheme),
          const SizedBox(height: 8),

          Divider(
            height: 1,
            color: colorScheme.outline.withOpacity(.65),
          ),

          // 24-Hour Timeline Grid
          Expanded(
            child: SingleChildScrollView(
              controller: _scrollController,
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final laneAreaWidth =
                      (constraints.maxWidth - 88.0)
                          .clamp(0.0, constraints.maxWidth)
                          .toDouble();
                  return SizedBox(
                  height: 24 * 60.0, // 60 pixels per hour
                  child: Stack(
                    children: [
                    // Hour grid lines & labels
                    ...List.generate(24, (hour) {
                      final topOffset = hour * 60.0;
                      final label = _formatHourLabel(hour, settings.use24HourClock);

                      return Positioned(
                        top: topOffset,
                        left: 0,
                        right: 0,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 60,
                              child: Padding(
                                padding: const EdgeInsets.only(left: 16),
                                child: Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Container(
                                height: 1,
                                color: colorScheme.outline.withValues(alpha: 0.65),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),

                    // Session Time Blocks (split at selected-day boundaries)
                    ...daySegments.map((segment) {
                      final session = segment.session;
                      final blockColor = colorForSession(session);
                      final tiny = segment.height < 14;
                      final compact = segment.height < 30;
                      final showSubtitle = segment.height >= 46 &&
                          session.bookTitle != null &&
                          session.bookTitle!.isNotEmpty;
                      return Positioned(
                        top: segment.top,
                        left: 72 +
                            (laneAreaWidth *
                                segment.laneIndex /
                                segment.laneCount),
                        width: laneAreaWidth / segment.laneCount,
                        height: segment.height,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Container(
                            key: ValueKey(
                              'calendar-session-${session.id}-${segment.top.toStringAsFixed(3)}',
                            ),
                            clipBehavior: Clip.hardEdge,
                            padding: EdgeInsets.symmetric(
                              horizontal: compact ? 4 : 8,
                              vertical: compact ? 1 : 4,
                            ),
                            decoration: BoxDecoration(
                              color: blockColor.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: blockColor.withValues(alpha: 0.55),
                                width: 1,
                              ),
                            ),
                            child: tiny
                                ? null
                                : ClipRect(
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerLeft,
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          session.subjectName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: compact ? 10 : 12,
                                            fontWeight: FontWeight.w700,
                                            color: blockColor,
                                          ),
                                        ),
                                        if (showSubtitle)
                                          Text(
                                            session.bookTitle!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 10,
                                              color: colorScheme.onSurfaceVariant,
                                            ),
                                          ),
                                      ],
                                      ),
                                    ),
                                  ),
                          ),
                        ),
                      );
                    }),

                    // Live Current Time Indicator Needle (if viewing today)
                    if (_selectedDay == today) _buildLiveTimeNeedle(now, colorScheme.primary),
                    ],
                  ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDay,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: 'Jump to date',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _selectedDay = DateTime(picked.year, picked.month, picked.day);
    });
  }

  List<_CalendarSessionSegment> _layoutOverlappingSegments(
    List<_CalendarSessionSegment> segments,
  ) {
    if (segments.length < 2) return segments;

    final sorted = [...segments]
      ..sort((a, b) {
        final byStart = a.top.compareTo(b.top);
        return byStart != 0 ? byStart : b.height.compareTo(a.height);
      });

    final result = <_CalendarSessionSegment>[];
    var cluster = <_CalendarSessionSegment>[];
    var clusterEnd = -1.0;

    void flushCluster() {
      if (cluster.isEmpty) return;
      final laneEnds = <double>[];
      final assignments = <_CalendarSessionSegment, int>{};

      for (final segment in cluster) {
        var lane = laneEnds.indexWhere((end) => end <= segment.top);
        if (lane == -1) {
          lane = laneEnds.length;
          laneEnds.add(segment.top + segment.height);
        } else {
          laneEnds[lane] = segment.top + segment.height;
        }
        assignments[segment] = lane;
      }

      final laneCount = laneEnds.length;
      for (final segment in cluster) {
        result.add(_CalendarSessionSegment(
          session: segment.session,
          top: segment.top,
          height: segment.height,
          durationMs: segment.durationMs,
          laneIndex: assignments[segment]!,
          laneCount: laneCount,
        ));
      }
      cluster = [];
      clusterEnd = -1.0;
    }

    for (final segment in sorted) {
      final end = segment.top + segment.height;
      if (cluster.isNotEmpty && segment.top >= clusterEnd) {
        flushCluster();
      }
      cluster.add(segment);
      if (end > clusterEnd) clusterEnd = end;
    }
    flushCluster();

    return result;
  }

  Widget _buildWeekdayStrip(
    DateTime today,
    int weekStartDay,
    ColorScheme colorScheme,
  ) {
    final accent = colorScheme.primary;
    final daysFromWeekStart = (_selectedDay.weekday - weekStartDay + 7) % 7;
    final weekStart = DateTime(
      _selectedDay.year,
      _selectedDay.month,
      _selectedDay.day - daysFromWeekStart,
    );
    final dayLabels = weekStartDay == DateTime.monday
        ? const ['M', 'T', 'W', 'T', 'F', 'S', 'S']
        : const ['S', 'M', 'T', 'W', 'T', 'F', 'S'];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: List.generate(7, (i) {
          final dayDate = DateTime(
            weekStart.year,
            weekStart.month,
            weekStart.day + i,
          );
          final isSelected = dayDate.year == _selectedDay.year &&
              dayDate.month == _selectedDay.month &&
              dayDate.day == _selectedDay.day;
          final isToday = dayDate.year == today.year &&
              dayDate.month == today.month &&
              dayDate.day == today.day;

          return InkWell(
            onTap: () => setState(() => _selectedDay = DateTime(dayDate.year, dayDate.month, dayDate.day)),
            borderRadius: BorderRadius.circular(14),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: isSelected
                  ? BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(14),
                    )
                  : null,
              child: Column(
                children: [
                  Text(
                    dayLabels[i],
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: isSelected
                          ? colorScheme.onPrimary
                          : colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    dayDate.day.toString().padLeft(2, '0'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: isSelected || isToday ? FontWeight.w800 : FontWeight.w500,
                      color: isSelected
                          ? colorScheme.onPrimary
                          : (isToday ? accent : colorScheme.onSurface),
                    ),
                  ),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _buildLiveTimeNeedle(DateTime now, Color accent) {
    final currentMinute = now.hour * 60.0 + now.minute;

    return Positioned(
      top: currentMinute,
      left: 54,
      right: 0,
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: accent,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: accent.withValues(alpha: 0.45),
                  blurRadius: 6,
                  spreadRadius: 2,
                ),
              ],
            ),
          ),
          Expanded(
            child: Container(
              height: 1.5,
              color: accent.withValues(alpha: 0.85),
            ),
          ),
        ],
      ),
    );
  }

  String _formatHourLabel(int hour, bool use24HourClock) {
    if (use24HourClock) return hour.toString().padLeft(2, '0') + ':00';
    if (hour == 0) return '12 am';
    if (hour < 12) return '$hour am';
    if (hour == 12) return '12 pm';
    return '${hour - 12} pm';
  }
}
