import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fl_chart/fl_chart.dart';
import '../../core/account/account_scope.dart';
import '../../core/cloud/cloud_config.dart';
import '../../core/format/formatters.dart';
import '../../core/models/reading_session.dart';
import '../../core/repository/subject_repository.dart';
import '../../core/services/pdf_service.dart';
import '../../core/settings/app_settings.dart';
import '../../stats/stats_engine.dart';
import '../../core/navigation/main_tab_navigation.dart';
import 'widgets/contribution_heatmap.dart';

class _ReportRange {
  final DateTime start;
  final DateTime end;

  const _ReportRange({required this.start, required this.end});
}

/// Reports Screen matching Toggl Track UI
/// Features:
/// 1. GitHub-style daily contribution square heatmap (weeks x 7 days)
/// 2. Filter Pills: "This week", "This month", "All time"
/// 3. Tracked Hours Big Counter (00:00:00) with "DETAILS" action
/// 4. GROUP BY: Projects / Categories Donut / Semi-Circle Chart
/// 5. Breakdown list with color swatches & hours
/// 6. Empty state support for every chart
/// 7. Working PDF export button
class ReportsScreen extends ConsumerStatefulWidget {
  final List<ReadingSession> sessions;

  const ReportsScreen({super.key, required this.sessions});

  @override
  ConsumerState<ReportsScreen> createState() => _ReportsScreenState();
}

class _ReportsScreenState extends ConsumerState<ReportsScreen> {
  String _selectedFilter = 'This week';

  _ReportRange? _selectedRange(int weekStartDay, DateTime now) {
    if (_selectedFilter == 'This week') {
      final daysFromWeekStart = (now.weekday - weekStartDay + 7) % 7;
      final startOfWeek = DateTime(
        now.year,
        now.month,
        now.day - daysFromWeekStart,
      );
      return _ReportRange(
        start: DateTime(startOfWeek.year, startOfWeek.month, startOfWeek.day),
        end: now,
      );
    }
    if (_selectedFilter == 'This month') {
      return _ReportRange(
        start: DateTime(now.year, now.month, 1),
        end: now,
      );
    }
    return null; // All time
  }

  List<ReadingSession> _filterSessions(
    List<ReadingSession> all,
    _ReportRange? range,
    int nowUtcMs,
  ) {
    final active = all.where((session) => session.deletedAt == null);
    if (range == null) return active.toList();
    return active
        .where((session) =>
            StatsEngine.activeDurationInLocalRange(
              session,
              range.start,
              range.end,
              nowUtcMs: nowUtcMs,
            ) >
            0)
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final settings = ref.watch(settingsProvider);
    final now = DateTime.now();
    final nowUtcMs = now.toUtc().millisecondsSinceEpoch;
    final range = _selectedRange(settings.weekStartDay, now);
    final filteredSessions =
        _filterSessions(widget.sessions, range, nowUtcMs);
    final dailyTotals = StatsEngine.calculateDailyTotals(widget.sessions);

    int focusedDurationFor(ReadingSession session) {
      if (range == null) {
        return StatsEngine.activeDurationMs(session, nowUtcMs: nowUtcMs);
      }
      return StatsEngine.activeDurationInLocalRange(
        session,
        range.start,
        range.end,
        nowUtcMs: nowUtcMs,
      );
    }

    // Sum only focused intervals that overlap the selected reporting period.
    final totalMs = filteredSessions.fold<int>(
      0,
      (total, session) => total + focusedDurationFor(session),
    );
    final formattedTotal = AppFormatters.formatDuration(
      totalMs,
      format: settings.durationFormat,
    );

    // Reports resolve historical session tags against all subjects (including archived)
    // so past sessions retain their original name and color instead of becoming Untagged.
    final availableTags =
        ref.watch(allSubjectsProvider).valueOrNull ?? const [];
    final tagNamesById = {
      for (final tag in availableTags) tag.id: tag.name,
    };
    final tagIdByLowerName = {
      for (final tag in availableTags) tag.name.trim().toLowerCase(): tag.id,
    };
    final Map<String, int> rawMsByKey = {
      for (final tag in availableTags) tag.id: 0,
    };
    for (final session in filteredSessions) {
      final raw = session.subjectId?.trim();
      final key = (raw == null || raw.isEmpty)
          ? '__untagged__'
          : rawMsByKey.containsKey(raw)
              ? raw
              : tagIdByLowerName[raw.toLowerCase()] ?? '__untagged__';
      rawMsByKey[key] = (rawMsByKey[key] ?? 0) + focusedDurationFor(session);
    }
    if ((rawMsByKey['__untagged__'] ?? 0) > 0) {
      tagNamesById['__untagged__'] = 'Untagged / Other';
    }
    final Map<String, int> distribution = {
      for (final entry in rawMsByKey.entries)
        entry.key: (entry.value / 60000).round(),
    };

    final sortedEntries = distribution.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final trackedEntries =
        sortedEntries.where((entry) => entry.value > 0).toList();
    final totalMins = trackedEntries.fold<int>(0, (sum, entry) => sum + entry.value);

    // Color palette (visible on both light and dark surfaces)
    const palette = [
      Color(0xFFC084FC), // Lavender purple
      Color(0xFFFACC15), // Amber yellow
      Color(0xFF38BDF8), // Sky blue
      Color(0xFF64748B), // Slate
      Color(0xFFF472B6), // Magenta pink
      Color(0xFF34D399), // Emerald
    ];

    Color? parseHexColor(String value) {
      final normalized = value.trim().replaceFirst('#', '');
      if (normalized.length != 6 && normalized.length != 8) return null;
      final parsed = int.tryParse(normalized, radix: 16);
      if (parsed == null) return null;
      return normalized.length == 6
          ? Color(0xFF000000 | parsed)
          : Color(parsed);
    }

    final tagColorsById = <String, Color>{
      for (final tag in availableTags)
        if (parseHexColor(tag.color) != null) tag.id: parseHexColor(tag.color)!,
    };

    Color colorForKey(String key) {
      final subjectColor = tagColorsById[key];
      if (subjectColor != null) return subjectColor;
      if (key == '__untagged__') return colorScheme.onSurfaceVariant;
      final hash = key.codeUnits.fold<int>(0, (h, c) => (h * 31 + c) & 0x7fffffff);
      return palette[hash % palette.length];
    }

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        elevation: 0,
        title: Text(
          'Reports',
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
              Icons.file_download_outlined,
              color: colorScheme.onSurfaceVariant,
            ),
            tooltip: 'Export PDF Report',
            onPressed: () async {
              try {
                final settings = ref.read(settingsProvider).toJson();
                final isCloud = CloudConfig.isEnabled && ref.read(accountScopeProvider).isUser;
                await SessionPdfService.printOrSharePdf(
                  filteredSessions,
                  settingsSnapshot: settings,
                  isCloudSync: isCloud,
                );
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('PDF report shared successfully.')),
                  );
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'Export failed: $e',
                        style: TextStyle(color: colorScheme.onError),
                      ),
                      backgroundColor: colorScheme.error,
                    ),
                  );
                }
              }
            },
          ),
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
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. GitHub Contribution Heatmap Card
            ContributionHeatmap(
              dailyTotals: dailyTotals,
              weeksToShow: 18,
              onCellTap: (date, mins) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      AppFormatters.formatDate(date, settings.dateFormat) +
                          ': ' + mins.toString() + ' minutes logged',
                    ),
                    duration: const Duration(seconds: 2),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              },
            ),
            const SizedBox(height: 16),

            // 2. Filter Pills Ribbon
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  Icon(
                    Icons.filter_alt_outlined,
                    size: 18,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  _buildFilterPill('This week', colorScheme),
                  const SizedBox(width: 8),
                  _buildFilterPill('This month', colorScheme),
                  const SizedBox(width: 8),
                  _buildFilterPill('All time', colorScheme),
                ],
              ),
            ),
            const SizedBox(height: 20),

            // 3. Tracked Hours Overview Card
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: colorScheme.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: colorScheme.outline,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(
                          'TRACKED HOURS (${_selectedFilter.toUpperCase()})',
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
                      const SizedBox(width: 8),
                      Text(
                        '${filteredSessions.length} SESSIONS',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.0,
                          color: colorScheme.primary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'TOTAL',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.2,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    formattedTotal,
                    style: TextStyle(
                      fontSize: 40,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -1.0,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),

            // 4. Available Tags with Donut & Breakdown
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: colorScheme.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: colorScheme.outline,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'AVAILABLE TAGS',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.2,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),

                  if (trackedEntries.isEmpty) ...[
                    // Empty state
                    Container(
                      height: 160,
                      alignment: Alignment.center,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.donut_large_rounded,
                            size: 48,
                            color: colorScheme.outline,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            availableTags.isEmpty
                                ? 'No tags available yet'
                                : 'No sessions recorded for this period',
                            style: TextStyle(
                              fontSize: 12,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ] else ...[
                    // Donut Chart
                    Center(
                      child: SizedBox(
                        height: 200,
                        width: 200,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            PieChart(
                              PieChartData(
                                sectionsSpace: 2,
                                centerSpaceRadius: 65,
                                startDegreeOffset: -90,
                                sections: List.generate(trackedEntries.length, (i) {
                                  final entry = trackedEntries[i];
                                  final color = colorForKey(entry.key);
                                  return PieChartSectionData(
                                    value: entry.value.toDouble(),
                                    color: color,
                                    radius: 20,
                                    showTitle: false,
                                    badgeWidget: null,
                                  );
                                }),
                              ),
                            ),
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${(totalMins / 60.0).toStringAsFixed(1)}h',
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.5,
                                    color: colorScheme.onSurface,
                                  ),
                                ),
                                Text(
                                  'Tags',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (sortedEntries.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    // Show every available tag, including tags with no time
                    // in the selected reporting period.
                    ...List.generate(sortedEntries.length, (i) {
                      final entry = sortedEntries[i];
                      final color = colorForKey(entry.key);
                      final h = (entry.value / 60.0).toStringAsFixed(1);
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6.0),
                        child: Row(
                          children: [
                            Container(
                              width: 10,
                              height: 10,
                              decoration: BoxDecoration(
                                color: color,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                tagNamesById[entry.key] ?? 'Unknown tag',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: colorScheme.onSurface,
                                ),
                              ),
                            ),
                            Text(
                              '${h}h (${entry.value}m)',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 40),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterPill(String title, ColorScheme colorScheme) {
    final isSelected = _selectedFilter == title;
    return InkWell(
      onTap: () => setState(() => _selectedFilter = title),
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected
              ? colorScheme.primary.withOpacity(0.14)
              : colorScheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected
                ? colorScheme.primary
                : colorScheme.outline,
          ),
        ),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
            color: isSelected
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
