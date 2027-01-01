import '../admin/client_operations.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'dart:async';
import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/account/account_scope.dart';
import '../../core/cloud/cloud_config.dart';
import '../../core/engine/stopwatch_engine.dart';
import '../../core/navigation/main_tab_navigation.dart';
import '../../core/models/reading_session.dart';
import '../../core/services/notification_service.dart';
import '../../core/services/completion_sound_service.dart';
import '../../core/repository/session_repository.dart';
import '../../core/repository/subject_repository.dart';
import '../../core/services/export_service.dart';
import '../../core/services/pdf_service.dart';
import '../../core/settings/app_settings.dart';
import '../../core/theme/theme_provider.dart';
import '../app_update/app_update_service.dart';
import '../app_update/update_dialog.dart';
import '../admin/admin_service.dart';
import '../admin/admin_dashboard_screen.dart';
import '../auth/application/auth_controller.dart';
import '../auth/presentation/auth_dialogs.dart';
import '../subjects/subject_management_screen.dart';
import '../timer/widgets/clock_face.dart';

/// Full Production Settings Screen matching Toggl Track UI
/// References:
/// - photo_2026-11-07_16-19-39.jpg
/// - photo_2026-11-07_16-19-45.jpg
/// - photo_2026-11-07_16-19-50.jpg
/// - photo_2026-11-07_16-19-55.jpg
final installedVersionProvider = FutureProvider<String>((ref) async {
  final info = await PackageInfo.fromPlatform();
  final version = info.version.trim();
  final build = info.buildNumber.trim();
  if (version.isEmpty) return 'Version unavailable';
  return build.isEmpty ? version : '$version+$build';
});

class TogglSettingsScreen extends ConsumerStatefulWidget {
  const TogglSettingsScreen({super.key});

  @override
  ConsumerState<TogglSettingsScreen> createState() => _TogglSettingsScreenState();
}

class _TogglSettingsScreenState extends ConsumerState<TogglSettingsScreen> {
  bool _checkingForUpdates = false;
  String? _updateStatus;

  String _completionSoundLabel(String id) {
    const labels = {
      'calm': 'Calm • Gentle alert',
      'rain': 'Rain • Soft ambience',
      'forest': 'Forest • Nature ambience',
      'ocean': 'Ocean • Waves',
      'bell': 'Bell • Gentle chime',
      'classic': 'Classic • Clock alert',
      'silent': 'Silent • No sound',
      'custom': 'Custom • Selected audio file',
    };
    return labels[id] ?? labels['calm']!;
  }

  Future<void> _showCompletionSoundPicker(
    BuildContext context,
    AppSettings settings,
  ) async {
    const themes = [
      ('calm', 'Calm', 'Gentle alert'),
      ('rain', 'Rain', 'Soft rain ambience'),
      ('forest', 'Forest', 'Birdsong and forest ambience'),
      ('ocean', 'Ocean', 'Soft ocean waves'),
      ('bell', 'Bell', 'Gentle bell chime'),
      ('classic', 'Classic', 'Classic clock chime'),
      ('silent', 'Silent', 'No sound'),
    ];
    var current = settings;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Completion sound'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ...themes.map(
                  (theme) => RadioListTile<String>(
                    value: theme.$1,
                    groupValue: current.completionSoundTheme,
                    title: Text(theme.$2),
                    subtitle: Text(theme.$3),
                    onChanged: (value) async {
                      if (value == null) return;
                      if (value == 'silent') {
                        await CompletionSoundService.stopPreview();
                      } else {
                        unawaited(CompletionSoundService.prepareFromUserGesture());
                      }
                      await ref.read(settingsProvider.notifier).update(
                            (s) => s.copyWith(completionSoundTheme: value),
                          );
                      if (!dialogContext.mounted) return;
                      current = ref.read(settingsProvider);
                      setDialogState(() {});
                      if (value != 'silent') {
                        try {
                          await CompletionSoundService.preview(current);
                        } catch (error) {
                          if (dialogContext.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Sound preview failed: $error')),
                            );
                          }
                        }
                      }
                    },
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.audio_file),
                  title: const Text('Choose custom audio'),
                  subtitle: Text(
                    current.completionSoundCustomData.isEmpty && current.completionSoundCustomPath.isEmpty
                        ? 'Choose a file to preview and use on completion'
                        : 'Selected audio · tap to replace',
                  ),
                  onTap: () async {
                    unawaited(CompletionSoundService.prepareFromUserGesture());
                    final result = await FilePicker.platform.pickFiles(
                      type: FileType.audio,
                      withData: true,
                    );
                    if (result == null || result.files.isEmpty) return;
                    final picked = result.files.single;
                    final bytes = picked.bytes;
                    if (bytes == null || bytes.isEmpty) {
                      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not read the selected audio file. Try another file.')));
                      return;
                    }
                    if (bytes.length > 5 * 1024 * 1024) {
                      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Audio files must be 5 MB or smaller.')));
                      return;
                    }
                    await CompletionSoundService.stopPreview();
                    await ref.read(settingsProvider.notifier).update((s) => s.copyWith(completionSoundTheme: 'custom', completionSoundCustomPath: '', completionSoundCustomData: base64Encode(bytes)));
                    if (!dialogContext.mounted) return;
                    current = ref.read(settingsProvider);
                    setDialogState(() {});
                    try {
                      await CompletionSoundService.preview(current);
                    } catch (_) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Could not preview this audio file.'),
                          ),
                        );
                      }
                    }
                  },
                ),
                if (current.completionSoundCustomData.isNotEmpty || current.completionSoundCustomPath.isNotEmpty)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      TextButton.icon(
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Play preview'),
                        onPressed: () async {
                          try {
                            await CompletionSoundService.preview(current);
                          } catch (_) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Preview playback failed.'),
                                ),
                              );
                            }
                          }
                        },
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.stop),
                        label: const Text('Stop'),
                        onPressed: CompletionSoundService.stopPreview,
                      ),
                    ],
                  ),
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    'Calm plays a system alert. Custom audio is previewed here and used at timer completion.',
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleSignOut() async {
    final auth = ref.read(authControllerProvider.notifier);
    if (auth.isTimerActive()) {
      final colorScheme = Theme.of(context).colorScheme;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AuthController.timerBlockedMessage,
            style: TextStyle(color: colorScheme.onErrorContainer),
          ),
          backgroundColor: colorScheme.errorContainer,
        ),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Sign out of PageClock?'),
        content: const Text(
          'Cloud sync will stop on this device. Your cloud sessions remain in your account, and you can sign in again anytime.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;
    final success = await auth.signOut();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          success
              ? 'Signed out. PageClock is now in local guest mode.'
              : ref.read(authControllerProvider).errorMessage ??
                  'Could not sign out. Please try again.',
        ),
        backgroundColor: success ? null : Theme.of(context).colorScheme.error,
      ),
    );
  }


  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colorScheme = Theme.of(context).colorScheme;
    final settings = ref.watch(settingsProvider);
    final settingsNotifier = ref.read(settingsProvider.notifier);
    final accountScope = ref.watch(accountScopeProvider);
    final isUserScope = CloudConfig.isEnabled && accountScope.isUser;
    final installedVersion = ref.watch(installedVersionProvider).when(
      data: (value) => value,
      loading: () => 'Reading version…',
      error: (_, __) => 'Version unavailable',
    );
    final adminAccess = ref.watch(adminAccessProvider);

    final localTzName = DateTime.now().timeZoneName;
    final localTzOffset = DateTime.now().timeZoneOffset;
    final hoursOffset = localTzOffset.inHours;
    final minsOffset = (localTzOffset.inMinutes.abs() % 60).toString().padLeft(2, '0');
    final sign = hoursOffset >= 0 ? '+' : '-';
    final tzFormatted = '(GMT$sign${hoursOffset.abs().toString().padLeft(2, '0')}:$minsOffset) $localTzName';

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        elevation: 0,
        leading: IconButton(
          icon: Icon(
            Icons.arrow_back,
            color: colorScheme.onSurface,
          ),
          onPressed: () {
            ref.read(mainTabNavigationIndexProvider.notifier).state = 0;
            if (Navigator.canPop(context)) {
              Navigator.pop(context);
            }
          },
        ),
        title: Text(
          'Settings',
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
            color: colorScheme.onSurface,
          ),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
            // WORKSPACE Section
            _buildSectionHeader('WORKSPACE', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Manage subjects & projects',
                  subtitle: 'Create, colour-code, rename and archive reading subjects',
                  isDark: isDark,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const SubjectManagementScreen(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),

            // GOALS & CONSISTENCY Section
            _buildSectionHeader('GOALS & CONSISTENCY', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Daily reading goal',
                  subtitle: '${settings.dailyGoalMinutes} minutes / day',
                  isDark: isDark,
                  onTap: () => _showGoalDialog(context, settings),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Streak threshold',
                  subtitle: '${settings.streakThresholdMinutes} minutes minimum to count toward streak',
                  isDark: isDark,
                  onTap: () => _showStreakThresholdDialog(context, settings),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Consistency window',
                  subtitle: '${settings.consistencyWindowDays} days',
                  isDark: isDark,
                  onTap: () => _showConsistencyWindowPicker(context, settings),
                ),
              ],
            ),
            const SizedBox(height: 24),

            // YOUR PROFILE Section
            _buildSectionHeader('YOUR PROFILE', isDark),
            _buildCard(
              isDark,
              [
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Device details and environment',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: colorScheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 14),
                      _buildProfileRow('Device Timezone', tzFormatted, isDark),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),

            // DATE AND TIME Section
            _buildSectionHeader('DATE AND TIME', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Clock Studio',
                  subtitle: ClockFaceView.categoryFor(settings.clockStyleId) + ' • ' + ClockFaceView.labelFor(settings.clockStyleId) + ' • Customize face, accent, seconds and date',
                  isDark: isDark,
                  onTap: () => _showClockStudio(context, settings),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Date format',
                  subtitle: settings.dateFormat,
                  isDark: isDark,
                  onTap: () => _showDateFormatPicker(context, settings),
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Use 24-hour clock',
                  value: settings.use24HourClock,
                  onChanged: (v) => settingsNotifier.update((s) => s.copyWith(use24HourClock: v)),
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Duration format',
                  subtitle: settings.durationFormat == 'digital' ? 'Digital (0:47:06)' : 'Human (47m 6s)',
                  isDark: isDark,
                  onTap: () => _showDurationFormatPicker(context, settings),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'First day of the week',
                  subtitle: settings.weekStartDay == DateTime.sunday ? 'Sunday' : 'Monday',
                  isDark: isDark,
                  onTap: () => _showWeekStartPicker(context, settings),
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Group similar time entries',
                  value: settings.groupSimilar,
                  onChanged: (v) => settingsNotifier.update((s) => s.copyWith(groupSimilar: v)),
                  isDark: isDark,
                ),
              ],
            ),
            const SizedBox(height: 24),

            // COMPLETION SOUND THEMES
            _buildSectionHeader('COMPLETION SOUNDS', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Completion sound theme',
                  subtitle: _completionSoundLabel(settings.completionSoundTheme),
                  isDark: isDark,
                  onTap: () => _showCompletionSoundPicker(context, settings),
                ),
              ],
            ),
            const SizedBox(height: 24),

            // TIMER DEFAULTS Section
            _buildSectionHeader('TIMER DEFAULTS', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Pomodoro intervals',
                  subtitle: '${settings.pomodoroFocusMinutes} min focus • ${settings.pomodoroShortBreakMinutes} min break • ${settings.pomodoroLongBreakMinutes} min long break',
                  isDark: isDark,
                  onTap: () => _showPomodoroSettingsDialog(context, settings),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Minimum session duration',
                  subtitle: '${settings.minSessionSeconds} seconds (prompts to discard if stopped sooner)',
                  isDark: isDark,
                  onTap: () => _showMinDurationPicker(context, settings),
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Pomodoro sound & chime',
                  value: settings.pomodoroSoundEnabled,
                  onChanged: (v) => settingsNotifier.update((s) => s.copyWith(pomodoroSoundEnabled: v)),
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Prompt running entry override',
                  subtitle: 'Warn before starting a new timer when one is active',
                  value: settings.promptRunningEntryOverride,
                  onChanged: (v) => settingsNotifier.update((s) => s.copyWith(promptRunningEntryOverride: v)),
                  isDark: isDark,
                ),
              ],
            ),
            const SizedBox(height: 24),

            // GENERAL Section
            _buildSectionHeader('GENERAL', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'App theme',
                  subtitle: ref.watch(appThemeIdProvider).displayName,
                  isDark: isDark,
                  onTap: () => _showThemeSelector(context),
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Haptic feedback',
                  value: settings.enableHaptics,
                  onChanged: (v) => settingsNotifier.update((s) => s.copyWith(enableHaptics: v)),
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'About PageClock',
                  subtitle: isUserScope ? '$installedVersion (Cloud Edition)' : '$installedVersion (Offline-First Edition)',
                  isDark: isDark,
                  onTap: () {
                    showAboutDialog(
                      context: context,
                      applicationName: 'PageClock',
                      applicationVersion: installedVersion,
                      applicationLegalese: isUserScope
                          ? 'Focus & Reading Tracker\nZero trackers • Synced to your account • Your data is yours.'
                          : '100% Offline-First Focus & Reading Tracker\nZero analytics • Zero cloud sync • Your data is yours.',
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 24),

            // APP UPDATES (Android APK self-updater only)
            if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) ...[
              _buildSectionHeader('APP UPDATES', isDark),
              _buildCard(
                isDark,
                [
                  _buildTile(
                    title: 'Check for updates',
                    subtitle: _checkingForUpdates
                        ? 'Checking GitHub Releases...'
                        : (_updateStatus ?? 'Check GitHub Releases for the latest APK'),
                    isDark: isDark,
                    onTap: _checkingForUpdates ? null : () => _checkForUpdates(context),
                  ),
                  if (_checkingForUpdates)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: LinearProgressIndicator(minHeight: 2),
                    ),
                ],
              ),
              const SizedBox(height: 24),
            ],

            // NOTIFICATIONS
            _buildSectionHeader('NOTIFICATIONS', isDark),
            _buildCard(
              isDark,
              [
                _buildSwitchTile(
                  title: 'Allow notifications',
                  subtitle: 'Enable PageClock alerts on this device',
                  value: settings.notificationsEnabled,
                  onChanged: _setNotificationsEnabled,
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Running timer notification',
                  subtitle: 'Keep an ongoing timer notification while PageClock is in the background',
                  value: settings.runningTimerNotification,
                  onChanged: _setRunningTimerNotification,
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Pomodoro completion alerts',
                  subtitle: 'Notify when focus or break intervals finish',
                  value: settings.pomodoroNotificationsEnabled,
                  onChanged: (value) => ref.read(settingsProvider.notifier).update(
                    (s) => s.copyWith(pomodoroNotificationsEnabled: value),
                  ),
                  isDark: isDark,
                ),
                _buildDivider(isDark),
                _buildSwitchTile(
                  title: 'Daily focus reminder',
                  subtitle: settings.smartDailyReminder
                      ? 'Every day at ${TimeOfDay(hour: settings.dailyReminderHour, minute: settings.dailyReminderMinute).format(context)}'
                      : 'Off • Choose a time for a daily reminder',
                  value: settings.smartDailyReminder,
                  onChanged: _setDailyReminder,
                  isDark: isDark,
                ),
                if (settings.smartDailyReminder) ...[
                  _buildDivider(isDark),
                  _buildTile(
                    title: 'Reminder time',
                    subtitle: TimeOfDay(
                      hour: settings.dailyReminderHour,
                      minute: settings.dailyReminderMinute,
                    ).format(context),
                    isDark: isDark,
                    onTap: () => _chooseDailyReminderTime(context, settings),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 24),

            // DATA & BACKUP Section
            _buildSectionHeader('DATA & BACKUP', isDark),
            _buildCard(
              isDark,
              [
                _buildTile(
                  title: 'Export full PDF report',
                  subtitle: 'Formatted report of all sessions, charts & logs',
                  isDark: isDark,
                  onTap: () => _handlePdfExport(context),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Export JSON backup (v2)',
                  subtitle: 'Complete database + settings export',
                  isDark: isDark,
                  onTap: () => _handleJsonExport(context),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Export CSV',
                  subtitle: 'Spreadsheet compatible data export',
                  isDark: isDark,
                  onTap: () => _handleCsvExport(context),
                ),
                _buildDivider(isDark),
                _buildTile(
                  title: 'Import backup file',
                  subtitle: 'Restore or merge JSON/CSV data safely',
                  isDark: isDark,
                  onTap: () => _handleImportBackup(context),
                ),
              ],
            ),
            const SizedBox(height: 32),

            // DANGER ZONE Section
            _buildSectionHeader('DANGER ZONE', isDark, isDanger: true),
            _buildCard(
              isDark,
              [
                _buildDangerTile(
                  title: 'Clear all sessions',
                  subtitle: 'Permanently deletes all recorded sessions. Preserves settings.',
                  isDark: isDark,
                  onTap: () => _showClearSessionsConfirmation(context),
                ),
                _buildDivider(isDark),
                _buildDangerTile(
                  title: 'Reset app to defaults',
                  subtitle: 'Wipes all sessions, subjects, and resets all settings to factory state.',
                  isDark: isDark,
                  onTap: () => _showResetAppConfirmation(context),
                ),
                if (isUserScope) ...[
                  _buildDivider(isDark),
                  _buildDangerTile(
                    title: 'Delete account',
                    subtitle: 'Permanently deletes your account and cloud-synced sessions across all devices.',
                    isDark: isDark,
                    onTap: () => showAccountMenuDialog(context),
                  ),
                ],
              ],
              borderColor: colorScheme.error.withOpacity(0.3),
            ),
            const SizedBox(height: 32),

            if (isUserScope) ...[
              _buildSectionHeader('INBOX', isDark),
              _buildCard(
                isDark,
                [
                  _buildTile(
                    title: 'Admin messages',
                    subtitle: 'Messages from your administrators',
                    isDark: isDark,
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const ClientInbox()),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
            ],
            if (adminAccess.valueOrNull == true) ...[
              const SizedBox(height: 32),
              _buildSectionHeader('ADMINISTRATION', isDark),
              _buildCard(
                isDark,
                [
                  _buildTile(
                    title: 'Open Admin Panel',
                    subtitle: 'Client directory, engagement and reading analytics',
                    isDark: isDark,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const AdminDashboardScreen(),
                      ),
                    ),
                  ),
                ],
              ),
            ],

            // ACCOUNT & CLOUD SYNC Section
            _buildSectionHeader('ACCOUNT & CLOUD SYNC', isDark),
            _buildCard(
              isDark,
              [
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            isUserScope ? Icons.cloud_done_rounded : Icons.cloud_queue_rounded,
                            size: 24,
                            color: isUserScope ? colorScheme.primary : colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  isUserScope ? 'Authenticated Account' : 'Guest / Offline Mode',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: colorScheme.onSurface,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  isUserScope
                                      ? 'Cloud sync active. Reading sessions are backed up across your devices.'
                                      : 'All sessions are stored 100% locally on this device.',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (isUserScope) ...[
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                icon: const Icon(Icons.manage_accounts_outlined, size: 18),
                                label: const Text('Account Details'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  side: BorderSide(
                                    color: Theme.of(context).colorScheme.outline,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                                onPressed: () => showAccountMenuDialog(context),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: ElevatedButton.icon(
                                icon: const Icon(Icons.logout_rounded, size: 18),
                                label: const Text('Sign Out'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: colorScheme.errorContainer,
                                  foregroundColor: colorScheme.onErrorContainer,
                                  elevation: 0,
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                                onPressed: _handleSignOut,
                              ),
                            ),
                          ],
                        ),
                      ] else if (CloudConfig.isEnabled) ...[
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            icon: const Icon(Icons.login_rounded, size: 18),
                            label: const Text('Sign In / Sync Account'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Theme.of(context).colorScheme.primary,
                              foregroundColor: Theme.of(context).colorScheme.onPrimary,
                              elevation: 0,
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onPressed: () => showSignInDialog(context),
                          ),
                        ),
                      ] else ...[
                        Text(
                          'Cloud sync is not configured in this build. Your sessions remain stored locally.',
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                                height: 1.4,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 36),
          ],
        ),
          ),
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String title, bool isDark, {bool isDanger = false}) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          letterSpacing: 1.2,
          color: isDanger ? colorScheme.error : colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildCard(bool isDark, List<Widget> children, {Color? borderColor}) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: borderColor ?? Theme.of(context).colorScheme.outline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _buildDivider(bool isDark) {
    return Divider(
      height: 1,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
    );
  }

  Widget _buildTile({
    required String title,
    required String subtitle,
    required bool isDark,
    VoidCallback? onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: SizedBox(
          width: double.infinity,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDangerTile({
    required String title,
    required String subtitle,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: SizedBox(
          width: double.infinity,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: colorScheme.error,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSwitchTile({
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
    required bool isDark,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final accent = ref.watch(appThemeIdProvider).palette.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            activeColor: accent,
            activeTrackColor: accent.withOpacity(0.32),
          ),
        ],
      ),
    );
  }

  Widget _buildProfileRow(String label, String value, bool isDark, {VoidCallback? onTap}) {
    final colorScheme = Theme.of(context).colorScheme;
    final content = Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right,
                  size: 16,
                  color: colorScheme.onSurfaceVariant,
                ),
              ],
            ],
          ),
        ),
      ],
    );
    if (onTap == null) return content;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: content,
      ),
    );
  }

  Future<void> _checkForUpdates(BuildContext context) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    setState(() {
      _checkingForUpdates = true;
      _updateStatus = null;
    });
    try {
      final result = await AppUpdateService().checkForUpdate(force: true);
      if (!mounted) return;
      if (result.hasUpdate && result.releaseInfo != null) {
        setState(() => _updateStatus = 'Update available • ${result.latestVersion}');
        await UpdateDialog.show(context, result.releaseInfo!);
      } else {
        final message = result.errorMessage ??
            'You are up to date • ${result.currentVersion}';
        setState(() => _updateStatus = message);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
        );
      }
    } catch (error) {
      if (mounted) {
        setState(() => _updateStatus = 'Could not check for updates');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Update check failed: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _checkingForUpdates = false);
    }
  }

  Future<bool> _ensureNotificationPermission() async {
    if (kIsWeb) return false;
    await NotificationService.initialize();
    return NotificationService.requestPermission();
  }

  Future<void> _setNotificationsEnabled(bool enabled) async {
    if (enabled) {
      final allowed = await _ensureNotificationPermission();
      if (!mounted) return;
      if (!allowed) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Notification permission was not granted. Enable it in Android Settings to use PageClock notifications.'),
          ),
        );
        return;
      }
      await ref.read(settingsProvider.notifier).update(
        (s) => s.copyWith(
          notificationsEnabled: true,
          runningTimerNotification: true,
        ),
      );
      if (!mounted) return;
      await NotificationService.syncTimer(
        ref.read(stopwatchProvider),
        ref.read(settingsProvider),
      );
      if (!mounted) return;
      await NotificationService.scheduleDailyReminder(ref.read(settingsProvider));
    } else {
      await ref.read(settingsProvider.notifier).update(
        (s) => s.copyWith(notificationsEnabled: false),
      );
      await NotificationService.disableNotifications();
    }
  }

  Future<void> _setRunningTimerNotification(bool enabled) async {
    if (enabled && !ref.read(settingsProvider).notificationsEnabled) {
      final allowed = await _ensureNotificationPermission();
      if (!mounted) return;
      if (!allowed) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Allow notifications first to show the running timer.')),
        );
        return;
      }
      await ref.read(settingsProvider.notifier).update(
        (s) => s.copyWith(
          notificationsEnabled: true,
          runningTimerNotification: true,
        ),
      );
    } else {
      await ref.read(settingsProvider.notifier).update(
        (s) => s.copyWith(runningTimerNotification: enabled),
      );
    }
    if (!mounted) return;
    await NotificationService.syncTimer(
      ref.read(stopwatchProvider),
      ref.read(settingsProvider),
    );
  }

  Future<void> _setDailyReminder(bool enabled) async {
    if (enabled && !ref.read(settingsProvider).notificationsEnabled) {
      final allowed = await _ensureNotificationPermission();
      if (!mounted) return;
      if (!allowed) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Allow notifications first to enable reminders.')),
        );
        return;
      }
      await ref.read(settingsProvider.notifier).update(
        (s) => s.copyWith(notificationsEnabled: true),
      );
    }
    if (!mounted) return;
    await ref.read(settingsProvider.notifier).update(
      (s) => s.copyWith(smartDailyReminder: enabled),
    );
    if (!mounted) return;
    await NotificationService.scheduleDailyReminder(ref.read(settingsProvider));
  }

  Future<void> _chooseDailyReminderTime(
    BuildContext context,
    AppSettings settings,
  ) async {
    final selected = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: settings.dailyReminderHour,
        minute: settings.dailyReminderMinute,
      ),
    );
    if (selected == null || !mounted) return;
    await ref.read(settingsProvider.notifier).update(
      (s) => s.copyWith(
        dailyReminderHour: selected.hour,
        dailyReminderMinute: selected.minute,
      ),
    );
    if (!mounted) return;
    await NotificationService.scheduleDailyReminder(ref.read(settingsProvider));
  }

  // --- Dialogs & Pickers ---

  void _showGoalDialog(BuildContext context, AppSettings settings) {
    int selected = settings.dailyGoalMinutes;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Daily Goal (Minutes)'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [15, 30, 45, 60, 90, 120].map((m) {
              return RadioListTile<int>(
                title: Text('$m minutes'),
                value: m,
                groupValue: selected,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(dailyGoalMinutes: val));
                    Navigator.pop(ctx);
                  }
                },
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  void _showStreakThresholdDialog(BuildContext context, AppSettings settings) {
    int selected = settings.streakThresholdMinutes;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Streak Minimum Threshold'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [5, 10, 15, 20, 30].map((m) {
              return RadioListTile<int>(
                title: Text('$m minutes / day'),
                value: m,
                groupValue: selected,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(streakThresholdMinutes: val));
                    Navigator.pop(ctx);
                  }
                },
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  void _showConsistencyWindowPicker(BuildContext context, AppSettings settings) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Consistency Window'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [7, 30, 90].map((d) {
              return RadioListTile<int>(
                title: Text('$d days'),
                value: d,
                groupValue: settings.consistencyWindowDays,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(consistencyWindowDays: val));
                    Navigator.pop(ctx);
                  }
                },
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  void _showDateFormatPicker(BuildContext context, AppSettings settings) {
    const formats = ['YYYY-MM-DD', 'MM/DD/YYYY', 'DD/MM/YYYY'];
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Date Format'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: formats.map((fmt) {
              return RadioListTile<String>(
                title: Text(fmt),
                value: fmt,
                groupValue: settings.dateFormat,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(dateFormat: val));
                    Navigator.pop(ctx);
                  }
                },
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  void _showDurationFormatPicker(BuildContext context, AppSettings settings) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Duration Format'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RadioListTile<String>(
                title: const Text('Digital (0:47:06)'),
                value: 'digital',
                groupValue: settings.durationFormat,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(durationFormat: val));
                    Navigator.pop(ctx);
                  }
                },
              ),
              RadioListTile<String>(
                title: const Text('Human (47m 6s)'),
                value: 'human',
                groupValue: settings.durationFormat,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(durationFormat: val));
                    Navigator.pop(ctx);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showWeekStartPicker(BuildContext context, AppSettings settings) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('First Day of the Week'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RadioListTile<int>(
                title: const Text('Monday'),
                value: DateTime.monday,
                groupValue: settings.weekStartDay,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(weekStartDay: val));
                    Navigator.pop(ctx);
                  }
                },
              ),
              RadioListTile<int>(
                title: const Text('Sunday'),
                value: DateTime.sunday,
                groupValue: settings.weekStartDay,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(weekStartDay: val));
                    Navigator.pop(ctx);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showMinDurationPicker(BuildContext context, AppSettings settings) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Minimum Session Duration'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [5, 10, 30, 60].map((sec) {
              return RadioListTile<int>(
                title: Text('$sec seconds'),
                value: sec,
                groupValue: settings.minSessionSeconds,
                onChanged: (val) {
                  if (val != null) {
                    ref.read(settingsProvider.notifier).update((s) => s.copyWith(minSessionSeconds: val));
                    Navigator.pop(ctx);
                  }
                },
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  Future<void> _showPomodoroSettingsDialog(
    BuildContext context,
    AppSettings settings,
  ) async {
    final updated = await showDialog<AppSettings>(
      context: context,
      builder: (_) => _PomodoroSettingsDialog(settings: settings),
    );
    if (updated == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setSettings(updated);
  }

  // --- Data & Backup Actions ---

  Future<void> _handlePdfExport(BuildContext context) async {
    try {
      final sessions = await ref.read(sessionRepositoryProvider).getAllSessions();
      final isCloud = CloudConfig.isEnabled && ref.read(accountScopeProvider).isUser;
      await SessionPdfService.printOrSharePdf(sessions, isCloudSync: isCloud);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PDF report generated successfully.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('PDF export failed: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _handleJsonExport(BuildContext context) async {
    try {
      final sessions = await ref.read(sessionRepositoryProvider).getAllSessions();
      final subjectRepository = ref.read(subjectRepositoryProvider);
      final storageIssue = subjectRepository.storageIssue;
      if (storageIssue != null) {
        throw StateError(
          'Subject backup was not created because local subject data could not be read safely: $storageIssue',
        );
      }
      final subjects = await subjectRepository.getAllSubjects(
        includeArchived: true,
      );
      final settingsJson = ref.read(settingsProvider).toJson();
      final jsonStr = SessionExportService.exportJsonBackupV2(
        sessions: sessions,
        settings: settingsJson,
        subjects: subjects.map((subject) => subject.toMap()).toList(),
      );

      await Clipboard.setData(ClipboardData(text: jsonStr));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('JSON v2 Backup with ${sessions.length} sessions and ${subjects.length} subjects copied to clipboard.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('JSON Export failed: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _handleCsvExport(BuildContext context) async {
    try {
      final sessions = await ref.read(sessionRepositoryProvider).getAllSessions();
      final csvData = SessionExportService.exportToCsv(sessions);
      await Clipboard.setData(ClipboardData(text: csvData));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('CSV with ${sessions.length} sessions copied to clipboard.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('CSV Export failed: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _handleImportBackup(BuildContext context) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json', 'csv'],
        withData: true,
      );

      if (result == null) return;
      String? content;
      if (result.files.isNotEmpty) {
        final bytes = result.files.first.bytes;
        if (bytes != null) {
          content = utf8.decode(bytes);
        }
      }

      if (content == null || content.isEmpty) {
        // Fallback: offer pasted text input dialog
        if (mounted) {
          _showPasteImportDialog(context);
        }
        return;
      }

      await _processImportContent(context, content);
    } catch (e) {
      if (mounted) {
        _showPasteImportDialog(context);
      }
    }
  }

  Future<void> _showPasteImportDialog(BuildContext context) async {
    final text = await showDialog<String>(
      context: context,
      builder: (_) => const _PasteImportDialog(),
    );
    if (text != null && text.isNotEmpty && mounted) {
      await _processImportContent(context, text);
    }
  }

  Future<void> _processImportContent(BuildContext context, String rawData) async {
    final repo = ref.read(sessionRepositoryProvider);
    final existingSessions = await repo.getAllSessions();
    final existingIds = existingSessions.map((s) => s.id).toSet();

    List<ReadingSession> importedSessions = [];
    Map<String, dynamic>? importedSettings;
    List<Map<String, dynamic>> importedSubjects = const [];

    if (rawData.trim().startsWith('{') || rawData.trim().startsWith('[')) {
      final parsed = SessionExportService.parseBackup(rawData);
      if (!parsed.isValid) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Import failed: ${parsed.errorMessage}'),
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
          );
        }
        return;
      }
      importedSessions = parsed.sessions;
      importedSettings = parsed.settings;
      importedSubjects = parsed.subjects;
    } else {
      try {
        importedSessions = SessionExportService.importFromCsv(rawData);
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('CSV import failed: $error'),
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
          );
        }
        return;
      }
    }

    if (importedSessions.isEmpty && importedSettings == null && importedSubjects.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No valid records found in import.')),
        );
      }
      return;
    }

    final subjectRepository = ref.read(subjectRepositoryProvider);
    final existingSubjects = await subjectRepository.getAllSubjects(
      includeArchived: true,
    );
    late final SubjectBackupPlan subjectPlan;
    try {
      subjectPlan = SessionExportService.planSubjectImport(
        backupSubjects: importedSubjects,
        existingSubjects: existingSubjects,
        legacySessionSubjectIds: importedSessions
            .map((session) => session.subjectId)
            .whereType<String>(),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Import failed: $error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
      return;
    }

    var subjectsAdded = 0;
    if (subjectPlan.subjectsToImport.isNotEmpty) {
      try {
        final result = await subjectRepository.importSubjects(
          subjectPlan.subjectsToImport,
        );
        subjectsAdded = result.added;
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Subject import failed: $error'),
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
          );
        }
        return;
      }
    }

    int newCount = 0;
    int dupCount = 0;

    for (final session in importedSessions) {
      final originalSubjectId = session.subjectId;
      final mappedSubjectId = originalSubjectId == null
          ? null
          : subjectPlan.subjectIdMap[originalSubjectId];
      final sessionToSave = mappedSubjectId != null &&
              mappedSubjectId != session.subjectId
          ? session.copyWith(subjectId: mappedSubjectId)
          : session;

      // Add each ID immediately so duplicate records inside the same backup
      // cannot overwrite one another during a single import pass.
      if (!existingIds.add(sessionToSave.id)) {
        dupCount++;
        continue;
      }
      await repo.saveSession(sessionToSave);
      newCount++;
    }

    if (importedSettings != null && mounted) {
      final restoreSettings = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Restore Settings?'),
          content: const Text('This backup contains configuration preferences. Would you like to restore them?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Skip')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Restore')),
          ],
        ),
      );

      if (restoreSettings == true) {
        try {
          final s = AppSettings.fromJson(importedSettings);
          await ref.read(settingsProvider.notifier).setSettings(s);
        } catch (_) {}
      }
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Import complete: $newCount sessions and $subjectsAdded subjects added, $dupCount duplicate sessions skipped.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  // --- Danger Zone Typed Confirmations ---

  Future<void> _showClearSessionsConfirmation(BuildContext context) async {
    final sessions = await ref.read(sessionRepositoryProvider).getAllSessions();
    final totalMs = sessions.fold<int>(0, (sum, s) => sum + s.durationMs);
    final hours = totalMs ~/ 3600000;
    final mins = (totalMs % 3600000) ~/ 60000;
    final isUserScope = CloudConfig.isEnabled && ref.read(accountScopeProvider).isUser;

    if (!mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _ClearSessionsDialog(
        sessionCount: sessions.length,
        hours: hours,
        mins: mins,
        isUserScope: isUserScope,
        onExportBackup: () => _handleJsonExport(ctx),
      ),
    );
    if (confirmed != true || !mounted) return;

    await ref.read(stopwatchEngineProvider.notifier).cancel();
    await ref.read(sessionRepositoryProvider).hardDeleteAll();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('All sessions have been permanently cleared.')),
      );
    }
  }

  Future<void> _showResetAppConfirmation(BuildContext context) async {
    if (!mounted) return;

    final isUserScope = CloudConfig.isEnabled && ref.read(accountScopeProvider).isUser;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _ResetAppDialog(
        isUserScope: isUserScope,
        onExportBackup: () => _handleJsonExport(ctx),
      ),
    );
    if (confirmed != true || !mounted) return;

    await ref.read(stopwatchEngineProvider.notifier).cancel();
    await ref.read(sessionRepositoryProvider).hardDeleteAll();
    await ref.read(subjectRepositoryProvider).clearAll();
    await ref.read(settingsProvider.notifier).resetToDefaults();
    if (!kIsWeb) {
      try {
        await NotificationService.disableNotifications();
      } catch (_) {}
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('App has been reset to defaults.')),
      );
    }
  }

  Future<void> _showClockStudio(BuildContext context, AppSettings settings) async {
    var selectedStyle = settings.clockStyleId;
    var selectedAccent = settings.clockAccentColor;
    var showSeconds = settings.clockShowSeconds;
    var showDate = settings.clockShowDate;
    var selectedCategory = ClockFaceView.categoryFor(selectedStyle);
    const colors = ['#F5A623', '#FF5C8A', '#43D9AD', '#64B5FF', '#C084FC', '#F4F1E8', '#FF4D4D'];
    final previewDate = DateTime.now();
    final isNarrow = MediaQuery.of(context).size.width < 600;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final categoryStyles = ClockFaceView.categoryIds[selectedCategory] ?? const <String>[];
          return AlertDialog(
            title: const Text('Clock Studio'),
            content: SizedBox(
              width: 600,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Choose a clock collection',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 10),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final entry in ClockFaceView.categoryIds.entries) ...[
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text(entry.key + '  ' + entry.value.length.toString()),
                                selected: selectedCategory == entry.key,
                                onSelected: (_) => setDialogState(() => selectedCategory = entry.key),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      selectedCategory,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      selectedCategory == 'Classic'
                          ? 'Six new traditional dials, plus the original analog face. Existing digital and ambient faces are preserved in their own collections.'
                          : 'All previously available PageClock faces remain available here.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: categoryStyles.length,
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: isNarrow ? 1 : 2,
                        mainAxisSpacing: 10,
                        crossAxisSpacing: 10,
                        childAspectRatio: isNarrow ? 1.75 : 1.18,
                      ),
                      itemBuilder: (context, index) {
                        final id = categoryStyles[index];
                        final selected = selectedStyle == id;
                        return InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () => setDialogState(() => selectedStyle = id),
                          child: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              color: Theme.of(context).colorScheme.surfaceContainerHighest.withOpacity(.28),
                              border: Border.all(
                                color: selected
                                    ? Theme.of(context).colorScheme.primary
                                    : Theme.of(context).colorScheme.outlineVariant,
                                width: selected ? 2 : 1,
                              ),
                            ),
                            child: Column(
                              children: [
                                Expanded(
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(9),
                                    child: ClockFaceView(
                                      styleId: id,
                                      leftText: '09',
                                      rightText: '41',
                                      secondsText: '26',
                                      badge: null,
                                      accentColor: ClockFaceView.colorFromHex(selectedAccent),
                                      showSeconds: false,
                                      showDate: false,
                                      date: previewDate,
                                      isDark: Theme.of(context).brightness == Brightness.dark,
                                      compact: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        ClockFaceView.labelFor(id),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    if (selected)
                                      Icon(
                                        Icons.check_circle,
                                        size: 16,
                                        color: Theme.of(context).colorScheme.primary,
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 18),
                    Text('Accent colour', style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 10,
                      children: [
                        for (final color in colors)
                          InkWell(
                            onTap: () => setDialogState(() => selectedAccent = color),
                            borderRadius: BorderRadius.circular(30),
                            child: Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: ClockFaceView.colorFromHex(color),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selectedAccent == color
                                      ? Theme.of(context).colorScheme.onSurface
                                      : Colors.transparent,
                                  width: 3,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Show seconds'),
                      value: showSeconds,
                      onChanged: (value) => setDialogState(() => showSeconds = value),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Show date'),
                      value: showDate,
                      onChanged: (value) => setDialogState(() => showDate = value),
                    ),
                    const Text(
                      'Clock faces render locally. Focus countdown, stopwatch and wall-clock modes remain part of the same fullscreen experience.',
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () async {
                  await ref.read(settingsProvider.notifier).update((current) => current.copyWith(
                    clockStyleId: selectedStyle,
                    clockAccentColor: selectedAccent,
                    clockShowSeconds: showSeconds,
                    clockShowDate: showDate,
                  ));
                  if (dialogContext.mounted) Navigator.pop(dialogContext);
                },
                child: const Text('Apply clock'),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showThemeSelector(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final currentTheme = ref.read(appThemeIdProvider);
    final themeOptions = <AppThemeId>[
      AppThemeId.pageClockClassic,
      ...AppThemeId.values.where((theme) => theme != AppThemeId.pageClockClassic),
    ];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.82,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 26),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 38,
                    height: 4,
                    decoration: BoxDecoration(
                      color: colors.outline.withOpacity(0.55),
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Make PageClock yours',
                            style: Theme.of(ctx).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.5,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${themeOptions.length} carefully balanced colour worlds',
                            style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close themes',
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: themeOptions.length,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                    mainAxisExtent: 142,
                  ),
                  itemBuilder: (context, index) {
                    final themeId = themeOptions[index];
                    return _buildThemeOption(
                      ctx: ctx,
                      themeId: themeId,
                      isSelected: currentTheme == themeId,
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildThemeOption({
    required BuildContext ctx,
    required AppThemeId themeId,
    required bool isSelected,
  }) {
    final palette = themeId.palette;
    return Material(
      color: palette.surface,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        onTap: () {
          ref.read(settingsProvider.notifier).update(
            (settings) => settings.copyWith(themeId: themeId.storageId),
          );
          Navigator.pop(ctx);
        },
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: isSelected ? palette.primary : palette.outline,
              width: isSelected ? 2 : 1,
            ),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: palette.primary.withOpacity(0.13),
                      blurRadius: 14,
                      offset: const Offset(0, 5),
                    ),
                  ]
                : const [],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Row(
                        children: palette.previewColors.map((color) {
                          return Expanded(
                            child: Container(height: 22, color: color),
                          );
                        }).toList(),
                      ),
                    ),
                  ),
                  if (isSelected) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.check_circle_rounded, color: palette.primary, size: 18),
                  ],
                ],
              ),
              const Spacer(),
              Text(
                themeId.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.text,
                  fontWeight: FontWeight.w800,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                themeId.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.textMuted,
                  fontSize: 10.5,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keeps its text controllers alive until the dialog route has fully left the
/// widget tree. The showDialog future can complete as the reverse transition
/// begins, so controllers created by the caller must not be disposed there.
class _PomodoroSettingsDialog extends StatefulWidget {
  const _PomodoroSettingsDialog({required this.settings});

  final AppSettings settings;

  @override
  State<_PomodoroSettingsDialog> createState() =>
      _PomodoroSettingsDialogState();
}

class _PomodoroSettingsDialogState extends State<_PomodoroSettingsDialog> {
  late final TextEditingController _focusController;
  late final TextEditingController _shortController;
  late final TextEditingController _longController;
  late int _longBreakInterval;
  late bool _autoStart;
  late bool _autoStartNextFocus;
  late bool _allowOvertime;
  late bool _strictFocus;
  bool _showValidationError = false;

  @override
  void initState() {
    super.initState();
    final settings = widget.settings;
    _focusController =
        TextEditingController(text: settings.pomodoroFocusMinutes.toString());
    _shortController = TextEditingController(
      text: settings.pomodoroShortBreakMinutes.toString(),
    );
    _longController =
        TextEditingController(text: settings.pomodoroLongBreakMinutes.toString());
    _longBreakInterval =
        settings.pomodoroLongBreakInterval.clamp(2, 10).toInt();
    _autoStart = settings.pomodoroAutoStart;
    _autoStartNextFocus = settings.pomodoroAutoStartNextFocus;
    _allowOvertime = settings.pomodoroAllowOvertime;
    _strictFocus = settings.pomodoroStrictFocus;
  }

  @override
  void dispose() {
    _focusController.dispose();
    _shortController.dispose();
    _longController.dispose();
    super.dispose();
  }

  int? _parseMinutes(TextEditingController controller, int maximum) {
    final value = int.tryParse(controller.text.trim());
    return value != null && value >= 1 && value <= maximum ? value : null;
  }

  void _save() {
    final focus = _parseMinutes(_focusController, 180);
    final shortBreak = _parseMinutes(_shortController, 120);
    final longBreak = _parseMinutes(_longController, 120);
    if (focus == null || shortBreak == null || longBreak == null) {
      setState(() => _showValidationError = true);
      return;
    }

    Navigator.of(context).pop(
      widget.settings.copyWith(
        pomodoroFocusMinutes: focus,
        pomodoroShortBreakMinutes: shortBreak,
        pomodoroLongBreakMinutes: longBreak,
        pomodoroLongBreakInterval: _longBreakInterval,
        pomodoroAutoStart: _autoStart,
        pomodoroAutoStartNextFocus: _autoStartNextFocus,
        pomodoroAllowOvertime: _allowOvertime,
        pomodoroStrictFocus: _strictFocus,
      ),
    );
  }

  Widget _durationInput(String label, TextEditingController controller) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: TextField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: false),
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        maxLength: 3,
        decoration: InputDecoration(
          labelText: label,
          suffixText: 'minutes',
          border: const OutlineInputBorder(),
          counterText: '',
        ),
        onChanged: (_) {
          if (_showValidationError) {
            setState(() => _showValidationError = false);
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Pomodoro Intervals'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _durationInput('Focus duration (1–180 min)', _focusController),
            _durationInput('Short break (1–120 min)', _shortController),
            _durationInput('Long break (1–120 min)', _longController),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(child: Text('Long break after:')),
                const SizedBox(width: 8),
                DropdownButton<int>(
                  value: _longBreakInterval,
                  items: List.generate(9, (index) => index + 2)
                      .map(
                        (value) => DropdownMenuItem(
                          value: value,
                          child: Text('$value sessions'),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    if (value != null) {
                      setState(() => _longBreakInterval = value);
                    }
                  },
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Auto-start breaks'),
              value: _autoStart,
              onChanged: (value) => setState(() => _autoStart = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Auto-start next focus'),
              value: _autoStartNextFocus,
              onChanged: (value) => setState(() => _autoStartNextFocus = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Flow overtime (count up past target)'),
              value: _allowOvertime,
              onChanged: (value) => setState(() => _allowOvertime = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Strict focus mode'),
              subtitle: const Text(
                'Lock tabs, project changes, and friend alerts during active focus',
              ),
              value: _strictFocus,
              onChanged: (value) => setState(() => _strictFocus = value),
            ),
            const Text(
              'Enter any whole number of minutes. Focus: 1–180; breaks: 1–120.',
              style: TextStyle(fontSize: 12),
            ),
            if (_showValidationError) ...[
              const SizedBox(height: 8),
              Text(
                'Enter valid whole-minute durations within the limits.',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _save,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _PasteImportDialog extends StatefulWidget {
  const _PasteImportDialog();

  @override
  State<_PasteImportDialog> createState() => _PasteImportDialogState();
}

class _PasteImportDialogState extends State<_PasteImportDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Import Backup'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Paste JSON or CSV backup content below:'),
            const SizedBox(height: 10),
            TextField(
              controller: _controller,
              maxLines: 8,
              decoration: const InputDecoration(
                hintText: '{"schema": 2, ...} or id,started_at_utc,...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: const Text('Import'),
        ),
      ],
    );
  }
}

class _ClearSessionsDialog extends StatefulWidget {
  const _ClearSessionsDialog({
    required this.sessionCount,
    required this.hours,
    required this.mins,
    required this.isUserScope,
    required this.onExportBackup,
  });

  final int sessionCount;
  final int hours;
  final int mins;
  final bool isUserScope;
  final VoidCallback onExportBackup;

  @override
  State<_ClearSessionsDialog> createState() => _ClearSessionsDialogState();
}

class _ClearSessionsDialogState extends State<_ClearSessionsDialog> {
  final _controller = TextEditingController();
  bool _canConfirm = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Clear All Sessions?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.isUserScope
                  ? 'This will permanently delete ${widget.sessionCount} sessions (${widget.hours} h ${widget.mins} m) from this browser and your account on all devices. Active timer will be cancelled. App settings will remain intact.'
                  : 'This will permanently delete ${widget.sessionCount} sessions (${widget.hours} h ${widget.mins} m) from this browser. Active timer will be cancelled. App settings will remain intact.',
              style: TextStyle(fontSize: 13, color: colorScheme.error),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              icon: const Icon(Icons.download_rounded, size: 16),
              label: const Text('Export backup first'),
              onPressed: widget.onExportBackup,
            ),
            const SizedBox(height: 16),
            const Text(
              'Type confirm to continue:',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'confirm',
                border: OutlineInputBorder(),
              ),
              onChanged: (text) {
                final matches = text.trim().toLowerCase() == 'confirm';
                if (matches != _canConfirm) {
                  setState(() => _canConfirm = matches);
                }
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: _canConfirm ? () => Navigator.pop(context, true) : null,
          child: const Text('Clear All'),
        ),
      ],
    );
  }
}

class _ResetAppDialog extends StatefulWidget {
  const _ResetAppDialog({
    required this.isUserScope,
    required this.onExportBackup,
  });

  final bool isUserScope;
  final VoidCallback onExportBackup;

  @override
  State<_ResetAppDialog> createState() => _ResetAppDialogState();
}

class _ResetAppDialogState extends State<_ResetAppDialog> {
  final _controller = TextEditingController();
  bool _canConfirm = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Reset App to Defaults?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.isUserScope
                  ? 'WARNING: This wipes all sessions from this browser and your account on all devices, custom subjects, and resets all settings (theme, goals, pomodoro) to default factory state.'
                  : 'WARNING: This wipes all sessions, custom subjects, and resets all settings (theme, goals, pomodoro) to default factory state.',
              style: TextStyle(
                fontSize: 13,
                color: colorScheme.error,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              icon: const Icon(Icons.download_rounded, size: 16),
              label: const Text('Export backup first'),
              onPressed: widget.onExportBackup,
            ),
            const SizedBox(height: 16),
            const Text(
              'Type confirm to continue:',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'confirm',
                border: OutlineInputBorder(),
              ),
              onChanged: (text) {
                final matches = text.trim().toLowerCase() == 'confirm';
                if (matches != _canConfirm) {
                  setState(() => _canConfirm = matches);
                }
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: _canConfirm ? () => Navigator.pop(context, true) : null,
          child: const Text('Reset App'),
        ),
      ],
    );
  }
}

