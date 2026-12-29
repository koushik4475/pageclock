import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../core/engine/stopwatch_engine.dart';
import '../../core/format/formatters.dart';
import '../../core/models/reading_session.dart';
import '../../core/settings/app_settings.dart';
import 'reading_desk_artwork.dart';
import '../../stats/stats_engine.dart';
import '../admin/client_operations.dart';
import '../auth/domain/auth_models.dart';
import '../friends/friend_unread_provider.dart';
import '../friends/friends_screen.dart';

/// Responsive home dashboard using only data already tracked by PageClock.
///
/// The dashboard is a presentation layer: session lifecycle, reports,
/// calendar, goals and timer behaviour remain owned by their existing screens.
class DashboardScreen extends StatelessWidget {
  final List<ReadingSession> sessions;
  final AppSettings settings;
  final StopwatchState stopwatchState;
  final ValueChanged<int> onNavigate;
  final VoidCallback onToggleTheme;
  final AuthUser? currentUser;
  final VoidCallback? onOpenProfile;

  const DashboardScreen({
    super.key,
    required this.sessions,
    required this.settings,
    required this.stopwatchState,
    required this.onNavigate,
    required this.onToggleTheme,
    this.currentUser,
    this.onOpenProfile,
  });

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final dailyTotals = StatsEngine.calculateDailyTotals(sessions);
    final todaySummary = StatsEngine.calculateDailyFocusSummary(
      sessions: sessions,
      localStart: today,
      localEnd: DateTime(today.year, today.month, today.day + 1),
      currentSession: stopwatchState.currentSession,
      nowUtcMs: now.toUtc().millisecondsSinceEpoch,
    );
    final todayMilliseconds = todaySummary.totalMilliseconds;
    final todayMinutes = todayMilliseconds ~/ 60000;
    final goalMinutes = settings.dailyGoalMinutes.clamp(1, 1440).toInt();
    final goalProgress =
        (todayMilliseconds / (goalMinutes * 60000)).clamp(0.0, 1.0).toDouble();
    final streaks = StatsEngine.calculateStreaks(
      dailyTotals: dailyTotals,
      today: today,
      thresholdMinutes: settings.streakThresholdMinutes,
    );

    final daysFromWeekStart = (today.weekday - settings.weekStartDay + 7) % 7;
    final weekStart = DateTime(
      today.year,
      today.month,
      today.day - daysFromWeekStart,
    );
    final week = List<_DayActivity>.generate(7, (index) {
      final date = DateTime(weekStart.year, weekStart.month, weekStart.day + index);
      final key = DateTime(date.year, date.month, date.day);
      return _DayActivity(
        date: date,
        minutes: dailyTotals[key] ?? 0,
      );
    });
    final weekMinutes = week.fold<int>(0, (sum, day) => sum + day.minutes);

    final recentSessions = sessions
        .where((session) =>
            session.deletedAt == null && session.endedAtUtc != null)
        .toList()
      ..sort((a, b) => (b.endedAtUtc ?? b.startedAtUtc)
          .compareTo(a.endedAtUtc ?? a.startedAtUtc));

    final profile = settings.profileName.trim();
    final firstName = profile.isEmpty ? '' : profile.split(RegExp(r'\s+')).first;
    final greeting = now.hour < 12
        ? 'Good morning'
        : (now.hour < 17 ? 'Good afternoon' : 'Good evening');
    final greetingLine = firstName.isEmpty ? greeting : '$greeting, $firstName';
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isDesktop = constraints.maxWidth >= 960;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1440),
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    constraints.maxWidth < 600 ? 16 : 28,
                    constraints.maxWidth < 600 ? 18 : 26,
                    constraints.maxWidth < 600 ? 16 : 28,
                    36,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _DashboardHeader(
                        greeting: greetingLine,
                        date: now,
                        profileName: currentUser?.displayName?.trim().isNotEmpty == true
                            ? currentUser!.displayName!.trim()
                            : profile,
                        avatarUrl: currentUser?.avatarUrl,
                        isDark: isDark,
                        showMobileActions: MediaQuery.sizeOf(context).width < 1120 && currentUser != null,
                        onToggleTheme: onToggleTheme,
                        onOpenProfile: onOpenProfile ?? () => onNavigate(4),
                      ),
                      const SizedBox(height: 24),
                      if (isDesktop)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              flex: 7,
                              child: Column(
                                children: [
                                  _FocusHeroCard(
                                    settings: settings,
                                    stopwatchState: stopwatchState,
                                    onOpenTimer: () => onNavigate(1),
                                    onOpenSettings: () => onNavigate(4),
                                    isDark: isDark,
                                  ),
                                  const SizedBox(height: 20),
                                  _WeeklyActivityCard(
                                    days: week,
                                    totalMinutes: weekMinutes,
                                    onOpenTimer: () => onNavigate(1),
                                  ),
                                  const SizedBox(height: 20),
                                  _RecentSessionsCard(
                                    sessions: recentSessions,
                                    durationFormat: settings.durationFormat,
                                    onOpenTimer: () => onNavigate(1),
                                    onViewReports: () => onNavigate(3),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 20),
                            Expanded(
                              flex: 4,
                              child: Column(
                                children: [
                                  _TodayProgressCard(
                                    todayMinutes: todayMinutes,
                                    goalMinutes: goalMinutes,
                                    progress: goalProgress,
                                  ),
                                  const SizedBox(height: 20),
                                  _MomentumCard(
                                    currentStreak: streaks.currentStreak,
                                    bestStreak: streaks.bestStreak,
                                    weeklyMinutes: weekMinutes,
                                  ),
                                  const SizedBox(height: 20),
                                  _QuickActionsCard(
                                    onNavigate: onNavigate,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        )
                      else ...[
                        _FocusHeroCard(
                          settings: settings,
                          stopwatchState: stopwatchState,
                          onOpenTimer: () => onNavigate(1),
                          onOpenSettings: () => onNavigate(4),
                          isDark: isDark,
                        ),
                        const SizedBox(height: 16),
                        if (constraints.maxWidth >= 680)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: _TodayProgressCard(
                                  todayMinutes: todayMinutes,
                                  goalMinutes: goalMinutes,
                                  progress: goalProgress,
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: _MomentumCard(
                                  currentStreak: streaks.currentStreak,
                                  bestStreak: streaks.bestStreak,
                                  weeklyMinutes: weekMinutes,
                                ),
                              ),
                            ],
                          )
                        else ...[
                          _TodayProgressCard(
                            todayMinutes: todayMinutes,
                            goalMinutes: goalMinutes,
                            progress: goalProgress,
                          ),
                          const SizedBox(height: 16),
                          _MomentumCard(
                            currentStreak: streaks.currentStreak,
                            bestStreak: streaks.bestStreak,
                            weeklyMinutes: weekMinutes,
                          ),
                        ],
                        const SizedBox(height: 16),
                        _WeeklyActivityCard(
                          days: week,
                          totalMinutes: weekMinutes,
                          onOpenTimer: () => onNavigate(1),
                        ),
                        const SizedBox(height: 16),
                        _RecentSessionsCard(
                          sessions: recentSessions,
                          durationFormat: settings.durationFormat,
                          onOpenTimer: () => onNavigate(1),
                          onViewReports: () => onNavigate(3),
                        ),
                        const SizedBox(height: 16),
                        _QuickActionsCard(
                          onNavigate: onNavigate,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _DashboardHeader extends StatelessWidget {
  final String greeting;
  final DateTime date;
  final String profileName;
  final String? avatarUrl;
  final bool isDark;
  final VoidCallback onToggleTheme;
  final VoidCallback onOpenProfile;
  final bool showMobileActions;

  const _DashboardHeader({
    required this.greeting,
    required this.date,
    required this.profileName,
    this.avatarUrl,
    required this.isDark,
    this.showMobileActions = false,
    required this.onToggleTheme,
    required this.onOpenProfile,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                greeting,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.9,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                DateFormat('EEEE, d MMMM y').format(date),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (showMobileActions) ...[
          IconButton(
            tooltip: 'Notifications',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ClientInbox()),
            ),
            icon: const Icon(Icons.notifications_outlined),
            color: colors.onSurfaceVariant,
            constraints: const BoxConstraints.tightFor(width: 44, height: 44),
            padding: EdgeInsets.zero,
          ),
          Consumer(
            builder: (context, ref, _) {
              final badge = ref.watch(friendUnreadProvider).totalBadgeCount;
              return Stack(
                clipBehavior: Clip.none,
                children: [
                  IconButton(
                    tooltip: badge > 0
                        ? 'Friends & chat ($badge unread)'
                        : 'Friends & chat',
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const FriendsScreen()),
                    ),
                    icon: const Icon(Icons.people_outline),
                    color: colors.onSurfaceVariant,
                    constraints: const BoxConstraints.tightFor(width: 44, height: 44),
                    padding: EdgeInsets.zero,
                  ),
                  if (badge > 0)
                    Positioned(
                      right: 4,
                      top: 4,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                          decoration: BoxDecoration(
                            color: colors.primary,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(
                              color: colors.surface,
                              width: 1.5,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            badge > 99 ? '99+' : '$badge',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: colors.onPrimary,
                              height: 1.0,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
        IconButton(
          tooltip: isDark
              ? 'Switch to PageClock Classic light mode'
              : 'Switch to Night Focus dark mode',
          onPressed: onToggleTheme,
          icon: Icon(
            isDark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
          ),
          color: colors.onSurfaceVariant,
          constraints: const BoxConstraints.tightFor(width: 44, height: 44),
          padding: EdgeInsets.zero,
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: 'Open account menu',
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onOpenProfile,
              borderRadius: BorderRadius.circular(24),
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: colors.primary.withOpacity(.12),
                  shape: BoxShape.circle,
                  border: Border.all(color: colors.outline),
                ),
                alignment: Alignment.center,
                child: avatarUrl != null && avatarUrl!.trim().isNotEmpty
                    ? ClipOval(
                        child: Image.network(
                          avatarUrl!,
                          width: 44,
                          height: 44,
                          fit: BoxFit.cover,
                          webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                          errorBuilder: (_, __, ___) =>
                              _ProfileFallback(name: profileName, color: colors.primary),
                        ),
                      )
                    : _ProfileFallback(name: profileName, color: colors.primary),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ProfileFallback extends StatelessWidget {
  final String name;
  final Color color;

  const _ProfileFallback({required this.name, required this.color});

  @override
  Widget build(BuildContext context) => Text(
        _profileInitials(name),
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w900,
          letterSpacing: .4,
        ),
      );
}

String _profileInitials(String name) {
  final parts = name.trim().split(RegExp(r'\s+')).where((part) => part.isNotEmpty).toList();
  if (parts.isEmpty) return 'PC';
  return parts.take(2).map((part) => part.substring(0, 1)).join().toUpperCase();
}

class _FocusHeroCard extends StatelessWidget {
  final AppSettings settings;
  final StopwatchState stopwatchState;
  final VoidCallback onOpenTimer;
  final VoidCallback onOpenSettings;
  final bool isDark;

  const _FocusHeroCard({
    required this.settings,
    required this.stopwatchState,
    required this.onOpenTimer,
    required this.onOpenSettings,
    required this.isDark,
  });

  String _elapsedLabel(int milliseconds) {
    final totalSeconds = (milliseconds / 1000).floor();
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasSession = stopwatchState.status != StopwatchStatus.idle;
    final isRunning = stopwatchState.status == StopwatchStatus.running;
    final timer = hasSession
        ? _elapsedLabel(stopwatchState.elapsedMs)
        : '${settings.pomodoroFocusMinutes.toString().padLeft(2, '0')}:00';
    final session = stopwatchState.currentSession;
    final sessionTitle = (session?.note?.trim().isNotEmpty ?? false)
        ? session!.note!.trim()
        : ((session?.subjectId?.trim().isNotEmpty ?? false)
            ? session!.subjectId!.trim()
            : 'A focused reading session');
    final heroTop = Color.lerp(
      colors.surface,
      colors.primary,
      isDark ? 0.08 : 0.04,
    )!;
    final heroBottom = Color.lerp(
      colors.surface,
      colors.primary,
      isDark ? 0.18 : 0.12,
    )!;

    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(minHeight: 300),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: colors.outline.withOpacity(.75)),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [heroTop, heroBottom],
        ),
        boxShadow: [
          BoxShadow(
            color: isDark
                ? colors.shadow.withOpacity(.22)
                : colors.primary.withOpacity(.08),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: colors.primary.withOpacity(.12),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.menu_book_rounded, size: 16, color: colors.primary),
                  const SizedBox(width: 7),
                  Text(
                    hasSession ? 'FOCUS IN PROGRESS' : 'READING & FOCUS',
                    style: TextStyle(
                      color: colors.primary,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            LayoutBuilder(
              builder: (context, constraints) {
                final compact = constraints.maxWidth < 480;
                final artworkWidth = constraints.maxWidth < 560 ? 196.0 : 248.0;
                final artworkHeight = artworkWidth * 0.75;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              timer,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: compact ? 49 : 68,
                                fontWeight: FontWeight.w800,
                                height: 1,
                                letterSpacing: -2.6,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: colors.onSurface,
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            hasSession
                                ? (isRunning ? 'Your session is running' : 'Your session is paused')
                                : 'Make a little room for what matters.',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface.withOpacity(.82),
                            ),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            hasSession ? sessionTitle : '${settings.pomodoroFocusMinutes}-minute focus preset',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!compact) ...[
                      const SizedBox(width: 16),
                      ReadingDeskArtwork(
                        width: artworkWidth,
                        height: artworkHeight,
                        isDark: isDark,
                        colorScheme: colors,
                      ),
                    ],
                  ],
                );
              },
            ),
            const SizedBox(height: 22),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.icon(
                  onPressed: onOpenTimer,
                  icon: Icon(hasSession ? Icons.open_in_new_rounded : Icons.play_arrow_rounded),
                  label: Text(hasSession ? 'Return to session' : 'Open Focus Timer'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
                    backgroundColor: colors.primary,
                    foregroundColor: colors.onPrimary,
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: onOpenSettings,
                  icon: const Icon(Icons.settings_outlined),
                  label: const Text('Settings & Clock Studio'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colors.onSurface,
                    side: BorderSide(color: colors.outline),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _TodayProgressCard extends StatelessWidget {
  final int todayMinutes;
  final int goalMinutes;
  final double progress;

  const _TodayProgressCard({
    required this.todayMinutes,
    required this.goalMinutes,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final remaining = (goalMinutes - todayMinutes).clamp(0, goalMinutes);
    final achieved = todayMinutes >= goalMinutes;
    return _DashboardPanel(
      title: 'Today at a glance',
      trailing: Text(
        'Goal: ${goalMinutes} min',
        style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 116,
            height: 116,
            child: Stack(
              alignment: Alignment.center,
              children: [
                SizedBox.expand(
                  child: CircularProgressIndicator(
                    value: progress,
                    strokeWidth: 10,
                    strokeCap: StrokeCap.round,
                    backgroundColor: colors.outline.withOpacity(.28),
                    color: colors.primary,
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '$todayMinutes',
                      style: TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -1,
                        color: colors.onSurface,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    Text('of $goalMinutes min', style: TextStyle(fontSize: 10, color: colors.onSurfaceVariant)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 18),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _MiniInsight(
                  icon: Icons.pie_chart_outline_rounded,
                  label: 'Goal progress',
                  value: '${(progress * 100).round()}%',
                  colors: colors,
                ),
                const SizedBox(height: 14),
                _MiniInsight(
                  icon: Icons.flag_rounded,
                  label: achieved ? 'Daily goal' : 'Still to go',
                  value: achieved ? 'Completed' : '$remaining min',
                  colors: colors,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MomentumCard extends StatelessWidget {
  final int currentStreak;
  final int bestStreak;
  final int weeklyMinutes;

  const _MomentumCard({
    required this.currentStreak,
    required this.bestStreak,
    required this.weeklyMinutes,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dailyAverage = (weeklyMinutes / 7).round();
    return _DashboardPanel(
      title: 'Your reading rhythm',
      child: Column(
        children: [
          Row(
            children: [
              _MomentumTile(
                icon: Icons.local_fire_department_rounded,
                value: '$currentStreak days',
                label: 'Current streak',
                colors: colors,
              ),
              const SizedBox(width: 10),
              _MomentumTile(
                icon: Icons.emoji_events_outlined,
                value: '$bestStreak days',
                label: 'Best streak',
                colors: colors,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: colors.primary.withOpacity(.08),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                Icon(Icons.insights_rounded, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    dailyAverage == 0
                        ? 'Daily pace: no sessions logged yet'
                        : 'Daily pace: $dailyAverage min / day',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: colors.onSurface,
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

class _WeeklyActivityCard extends StatelessWidget {
  final List<_DayActivity> days;
  final int totalMinutes;
  final VoidCallback onOpenTimer;

  const _WeeklyActivityCard({
    required this.days,
    required this.totalMinutes,
    required this.onOpenTimer,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final maxMinutes = math.max(1, days.fold<int>(0, (max, day) => math.max(max, day.minutes)));
    final hours = totalMinutes ~/ 60;
    final minutes = totalMinutes % 60;

    return _DashboardPanel(
      title: 'This week',
      trailing: Text(
        '${hours}h ${minutes}m total',
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: colors.primary),
      ),
      child: totalMinutes == 0
          ? Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
              decoration: BoxDecoration(
                color: colors.primary.withOpacity(.055),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: colors.outline.withOpacity(.55)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: colors.primary.withOpacity(.12),
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: Icon(
                      Icons.auto_graph_rounded,
                      color: colors.primary,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Your weekly rhythm starts here',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: colors.onSurface,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          'Daily focus bars will chart here once you complete a session.',
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.35,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Your focused time, day by day',
                  style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 18),
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 132),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: days.map((day) {
                      final ratio = day.minutes / maxMinutes;
                      final barHeight = day.minutes == 0
                          ? 4.0
                          : (ratio * 84).clamp(8.0, 84.0).toDouble();
                      final isToday = DateUtils.isSameDay(day.date, DateTime.now());
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  day.minutes == 0 ? '—' : '${day.minutes}m',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Container(
                                height: barHeight,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(7),
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: isToday
                                        ? [colors.primary, colors.primary.withOpacity(.58)]
                                        : [
                                            colors.primary.withOpacity(.7),
                                            colors.primary.withOpacity(.28),
                                          ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: 7),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  DateFormat('E').format(day.date),
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: isToday ? FontWeight.w800 : FontWeight.w500,
                                    color: isToday ? colors.primary : colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ],
            ),
    );
  }
}

class _RecentSessionsCard extends StatelessWidget {
  final List<ReadingSession> sessions;
  final String durationFormat;
  final VoidCallback onOpenTimer;
  final VoidCallback onViewReports;

  const _RecentSessionsCard({
    required this.sessions,
    required this.durationFormat,
    required this.onOpenTimer,
    required this.onViewReports,
  });

  String _sessionName(ReadingSession session) {
    final note = session.note?.trim() ?? '';
    if (note.isNotEmpty) return note;
    final subject = session.subjectId?.trim() ?? '';
    return subject.isNotEmpty ? subject : 'Focus session';
  }

  String _sessionDate(ReadingSession session) {
    final localTime = DateTime.fromMillisecondsSinceEpoch(
      session.startedAtUtc,
      isUtc: true,
    ).add(Duration(minutes: session.tzOffsetMin));
    return DateFormat('EEE, h:mm a').format(localTime);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final items = sessions.take(4).toList();
    return _DashboardPanel(
      title: 'Recent sessions',
      trailing: TextButton(
        onPressed: onViewReports,
        child: const Text('View insights'),
      ),
      child: items.isEmpty
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Column(
                children: [
                  Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(
                      color: colors.primary.withOpacity(.09),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(Icons.menu_book_rounded, size: 34, color: colors.primary),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Your reading journey starts here',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: colors.onSurface,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    'Finished sessions will be listed here with their duration and timestamp.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: onOpenTimer,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('Start your first session'),
                  ),
                ],
              ),
            )
          : Column(
              children: [
                for (var index = 0; index < items.length; index++) ...[
                  _RecentSessionRow(
                    title: _sessionName(items[index]),
                    subtitle: _sessionDate(items[index]),
                    duration: AppFormatters.formatDuration(
                      StatsEngine.activeDurationMs(items[index]),
                      format: durationFormat,
                    ),
                    colors: colors,
                  ),
                  if (index != items.length - 1)
                    Divider(height: 18, color: colors.outline.withOpacity(.5)),
                ],
              ],
            ),
    );
  }
}

class _QuickActionsCard extends StatelessWidget {
  final ValueChanged<int> onNavigate;

  const _QuickActionsCard({required this.onNavigate});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final actions = [
      (
        icon: Icons.play_circle_outline_rounded,
        label: 'Focus timer',
        index: 1,
      ),
      (
        icon: Icons.calendar_month_rounded,
        label: 'Calendar',
        index: 2,
      ),
      (
        icon: Icons.bar_chart_rounded,
        label: 'Reports',
        index: 3,
      ),
    ];

    return _DashboardPanel(
      title: 'Quick actions',
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 380) {
            return Row(
              children: [
                for (var i = 0; i < actions.length; i++) ...[
                  Expanded(
                    child: _QuickAction(
                      icon: actions[i].icon,
                      label: actions[i].label,
                      onTap: () => onNavigate(actions[i].index),
                      colors: colors,
                    ),
                  ),
                  if (i != actions.length - 1) const SizedBox(width: 10),
                ],
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < actions.length; i++) ...[
                _QuickAction(
                  icon: actions[i].icon,
                  label: actions[i].label,
                  onTap: () => onNavigate(actions[i].index),
                  colors: colors,
                ),
                if (i != actions.length - 1) const SizedBox(height: 8),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _DashboardPanel extends StatelessWidget {
  final String title;
  final Widget? trailing;
  final Widget child;

  const _DashboardPanel({
    required this.title,
    required this.child,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colors.outline.withOpacity(.75)),
        boxShadow: [
          BoxShadow(
            color: colors.shadow.withOpacity(
              Theme.of(context).brightness == Brightness.dark ? .14 : .05,
            ),
            blurRadius: 20,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -.35,
                    color: colors.onSurface,
                  ),
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    );
  }
}

class _MiniInsight extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final ColorScheme colors;

  const _MiniInsight({
    required this.icon,
    required this.label,
    required this.value,
    required this.colors,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: colors.primary.withOpacity(.10),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(icon, color: colors.primary, size: 18),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(fontSize: 10, color: colors.onSurfaceVariant)),
              const SizedBox(height: 2),
              Text(
                value,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: colors.onSurface,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MomentumTile extends StatelessWidget {
  final IconData icon;
  final String value;
  final String label;
  final ColorScheme colors;

  const _MomentumTile({
    required this.icon,
    required this.value,
    required this.label,
    required this.colors,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colors.primary.withOpacity(.08),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: colors.primary, size: 21),
            const SizedBox(height: 10),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(fontSize: 10, color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _RecentSessionRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final String duration;
  final ColorScheme colors;

  const _RecentSessionRow({
    required this.title,
    required this.subtitle,
    required this.duration,
    required this.colors,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: colors.primary.withOpacity(.10),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Icon(Icons.menu_book_rounded, color: colors.primary, size: 21),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          duration,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w800,
            color: colors.onSurface,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _QuickAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final ColorScheme colors;

  const _QuickAction({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.colors,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: colors.primary.withOpacity(.08),
      borderRadius: BorderRadius.circular(15),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(15),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          child: Row(
            children: [
              Icon(icon, color: colors.primary, size: 19),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: colors.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DayActivity {
  final DateTime date;
  final int minutes;

  const _DayActivity({required this.date, required this.minutes});
}
