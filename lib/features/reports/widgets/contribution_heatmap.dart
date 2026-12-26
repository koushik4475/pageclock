import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

/// GitHub Contribution Matrix Heatmap Widget
/// Displays a multi-week square grid (7 rows: Sun-Sat) with activity intensity levels
class ContributionHeatmap extends StatelessWidget {
  final Map<DateTime, int>
      dailyTotals; // Key: Date normalized to midnight, Value: minutes
  final int weeksToShow;
  final Function(DateTime date, int minutes)? onCellTap;

  const ContributionHeatmap({
    super.key,
    required this.dailyTotals,
    this.weeksToShow = 16,
    this.onCellTap,
  });

  Color _getColorForIntensity(
    int minutes,
    bool isDark,
    ColorScheme colorScheme,
  ) {
    if (minutes <= 0) {
      return isDark ? const Color(0xFF1E1E24) : const Color(0xFFEBEDF0);
    } else if (minutes < 15) {
      return isDark ? const Color(0xFF0E4429) : const Color(0xFF9BE9A8);
    } else if (minutes < 30) {
      return isDark ? const Color(0xFF006D32) : const Color(0xFF40C463);
    } else if (minutes < 60) {
      return isDark ? const Color(0xFF26A641) : const Color(0xFF30A14E);
    } else {
      return isDark ? const Color(0xFF39D353) : const Color(0xFF216E39);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colorScheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    // Calculate grid start date: align to Sunday
    // weeksToShow weeks ago Sunday
    final currentWeekday =
        today.weekday % 7; // Sunday is 0, Monday is 1, ..., Saturday is 6
    final thisSunday =
        DateTime(today.year, today.month, today.day - currentWeekday);
    final startDate = DateTime(
        thisSunday.year, thisSunday.month, thisSunday.day - (weeksToShow - 1) * 7);

    // Group weeks
    final List<List<DateTime>> weeks = [];
    for (int w = 0; w < weeksToShow; w++) {
      final List<DateTime> weekDays = [];
      for (int d = 0; d < 7; d++) {
        final day = DateTime(
            startDate.year, startDate.month, startDate.day + (w * 7) + d);
        weekDays.add(day);
      }
      weeks.add(weekDays);
    }

    // Month labels for columns
    final List<String> monthLabels = [];
    for (int w = 0; w < weeksToShow; w++) {
      final firstDayOfWeek = weeks[w].first;
      if (w == 0 || firstDayOfWeek.day <= 7) {
        monthLabels.add(DateFormat('MMM').format(firstDayOfWeek));
      } else {
        monthLabels.add('');
      }
    }

    const dayLabels = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: colorScheme.outline,
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header: Title + Legend
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Icon(
                      Icons.grid_view_rounded,
                      size: 16,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'CONTRIBUTION GRID',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.2,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // Intensity Legend
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Less',
                    style: TextStyle(
                      fontSize: 10,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 4),
                  ...[0, 10, 25, 45, 75].map((lvl) {
                    return Container(
                      width: 10,
                      height: 10,
                      margin: const EdgeInsets.symmetric(horizontal: 1.5),
                      decoration: BoxDecoration(
                        color: _getColorForIntensity(lvl, isDark, colorScheme),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    );
                  }),
                  const SizedBox(width: 4),
                  Text(
                    'More',
                    style: TextStyle(
                      fontSize: 10,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 16),

          LayoutBuilder(
            builder: (context, constraints) {
              final cellExtent = constraints.maxWidth < 600 ? 48.0 : 24.0;
              final squareSize = cellExtent * 0.75;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Keep weekday labels visible while the weeks scroll.
                  Padding(
                    padding: const EdgeInsets.only(top: 18, right: 6),
                    child: Column(
                      children: List.generate(7, (d) {
                        return SizedBox(
                          height: cellExtent,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              d.isEven ? dayLabels[d] : '',
                              style: TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w500,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        );
                      }),
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true, // Start with the most recent weeks.
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: List.generate(weeks.length, (wIdx) {
                          final week = weeks[wIdx];
                          final monthText = monthLabels[wIdx];

                          return SizedBox(
                            width: cellExtent,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // Month Header
                                SizedBox(
                                  width: cellExtent,
                                  height: 14,
                                  child: OverflowBox(
                                    maxWidth: 48,
                                    alignment: Alignment.center,
                                    child: Text(
                                      monthText,
                                      maxLines: 1,
                                      softWrap: false,
                                      overflow: TextOverflow.visible,
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w600,
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 4),

                                // 7 Days in Week
                                ...List.generate(7, (dIdx) {
                                  final date = week[dIdx];
                                  final isFuture = date.isAfter(today);
                                  final normalizedDate =
                                      DateTime(date.year, date.month, date.day);
                                  final minutes =
                                      dailyTotals[normalizedDate] ?? 0;

                                  return Tooltip(
                                    message:
                                        '${DateFormat('EEE, MMM d').format(date)}: ${minutes}m focus',
                                    preferBelow: false,
                                    child: InkWell(
                                      key: ValueKey(
                                          'heatmap-day-${date.year}-${date.month}-${date.day}'),
                                      onTap: isFuture
                                          ? null
                                          : () {
                                              if (onCellTap != null) {
                                                onCellTap!(
                                                    normalizedDate, minutes);
                                              }
                                            },
                                      borderRadius: BorderRadius.circular(3),
                                      child: SizedBox(
                                        width: cellExtent,
                                        height: cellExtent,
                                        child: Center(
                                          child: Container(
                                            width: squareSize,
                                            height: squareSize,
                                            decoration: BoxDecoration(
                                              color: isFuture
                                                  ? Colors.transparent
                                                  : _getColorForIntensity(
                                                      minutes,
                                                      isDark,
                                                      colorScheme,
                                                    ),
                                              borderRadius:
                                                  BorderRadius.circular(3),
                                              border: date == today
                                                  ? Border.all(
                                                      color:
                                                          colorScheme.primary,
                                                      width: 1.5,
                                                    )
                                                  : null,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                }),
                              ],
                            ),
                          );
                        }),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
