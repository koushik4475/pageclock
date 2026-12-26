import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Primary top-level destinations in the PageClock navigation shell.
enum MainTab {
  dashboard(
    label: 'Dashboard',
    icon: Icons.space_dashboard_outlined,
    selectedIcon: Icons.space_dashboard_rounded,
  ),
  timer(
    label: 'Timer',
    icon: Icons.timer_outlined,
    selectedIcon: Icons.timer_rounded,
  ),
  calendar(
    label: 'Calendar',
    icon: Icons.calendar_month_outlined,
    selectedIcon: Icons.calendar_month_rounded,
  ),
  reports(
    label: 'Reports',
    icon: Icons.insights_outlined,
    selectedIcon: Icons.insights_rounded,
  ),
  settings(
    label: 'Settings',
    icon: Icons.settings_outlined,
    selectedIcon: Icons.settings_rounded,
  );

  final String label;
  final IconData icon;
  final IconData selectedIcon;

  const MainTab({
    required this.label,
    required this.icon,
    required this.selectedIcon,
  });

  /// Resolves an arbitrary persisted or callback index into a valid [MainTab].
  static MainTab fromIndex(int index) {
    final clamped = index.clamp(0, values.length - 1).toInt();
    return values[clamped];
  }
}

/// Selected tab index in the main PageClock navigation shell.
final mainTabNavigationIndexProvider = StateProvider<int>((ref) => MainTab.dashboard.index);
