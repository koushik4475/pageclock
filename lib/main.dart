import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/account/account_scope.dart';
import 'core/cloud/auth_callback.dart';
import 'core/cloud/cloud_config.dart';
import 'core/repository/web_session_migration.dart';
import 'core/models/reading_session.dart';
import 'core/navigation/main_tab_navigation.dart';
import 'core/navigation/initial_destination.dart';
import 'core/engine/stopwatch_engine.dart';
import 'core/services/notification_service.dart';
import 'core/services/push_token_service.dart';
import 'core/repository/session_repository.dart';
import 'core/settings/app_settings.dart';
import 'core/sync/sync_coordinator.dart';
import 'core/theme/theme_provider.dart';
import 'core/widgets/pageclock_brand_mark.dart';
import 'features/admin/client_operations.dart';
import 'features/app_update/app_update_service.dart';
import 'features/auth/application/auth_controller.dart';
import 'features/auth/presentation/auth_dialogs.dart';
import 'features/app_update/update_dialog.dart';
import 'features/calendar/calendar_screen.dart';
import 'features/calls/call_service.dart';
import 'features/calls/incoming_call_listener.dart';
import 'features/dashboard/dashboard_screen.dart';
import 'features/friends/friend_message_notifier.dart';
import 'features/friends/friend_unread_provider.dart';
import 'features/friends/friends_screen.dart';
import 'features/onboarding/presentation/onboarding_screen.dart';
import 'features/profile/client_profile_screen.dart';
import 'features/reports/reports_screen.dart';
import 'features/settings/toggl_settings_screen.dart';
import 'features/timer/toggl_timer_screen.dart';

export 'core/theme/app_colors.dart';

final sessionsStreamProvider = StreamProvider<List<ReadingSession>>((ref) {
  final repo = ref.watch(sessionRepositoryProvider);
  return repo.watchAllSessions();
});

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 1. Sanitize OAuth callback URLs on web before Flutter router mounts
  AuthCallbackSanitizer.sanitizeFragment();

  final prefs = await SharedPreferences.getInstance();

  // 2. Run legacy v1 -> v2 guest migration safely & idempotently on web
  if (kIsWeb) {
    try {
      await WebSessionMigration.migrateLegacyV1ToV2Guest(prefs);
    } catch (e) {
      debugPrint('[Main] Legacy migration error: $e');
    }
  }

  // 3. Initialize Supabase if cloud auth is enabled
  if (CloudConfig.isEnabled) {
    try {
      await Supabase.initialize(
        url: CloudConfig.supabaseUrl,
        publishableKey: CloudConfig.supabasePublishableKey,
        authOptions: const FlutterAuthClientOptions(
          authFlowType: AuthFlowType.pkce,
        ),
      );
      final restoredUser = Supabase.instance.client.auth.currentUser;
      if (restoredUser != null) {
        // Restore the correct native/web account partition before repositories
        // are created, so offline launches never briefly expose guest history.
        await prefs.setString(
          AccountScope.activeScopeKey,
          'user:${restoredUser.id}',
        );
        // A successful OAuth redirect is a completed onboarding action.
        // Persist this before the first frame so the welcome screen cannot
        // trap an authenticated user after Google returns to the web app.
        await prefs.setBool(OnboardingCompletedNotifier.key, true);
      }
    } catch (e) {
      debugPrint('[Main] Cloud auth initialization warning: $e');
    }
  }

  await NotificationService.initialize();
  await PushTokenService.registerBackgroundHandlerEarly();
  // Request notification permission on first Android launch; audio playback does not require storage permission.
  try { await NotificationService.requestPermission(); } catch (e) { debugPrint('[Main] Notification permission request skipped: $e'); }

  runApp(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
      ],
      child: const PageClockApp(),
    ),
  );
}

class PageClockApp extends ConsumerWidget {
  const PageClockApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appThemeId = ref.watch(appThemeIdProvider);
    final selectedTheme = appThemeDataFor(appThemeId);
    final onboardingCompleted = ref.watch(onboardingCompletedProvider);
    // OAuth returns to the app in a fresh browser load, so the dialog's
    // original navigation callback cannot run. Observe the restored Supabase
    // session at the app root and route authenticated users straight to the
    // workspace.
    final isAuthenticated = ref.watch(authControllerProvider.select((state) => state.user != null));

    return MaterialApp(
      navigatorKey: pageClockNavigatorKey,
      title: 'PageClock',
      debugShowCheckedModeBanner: false,
      theme: selectedTheme,
      darkTheme: selectedTheme,
      builder: (context, child) => IncomingCallListener(
        child: child ?? const SizedBox.shrink(),
      ),
      // The HTML shell already provides the web loading screen. Skip the
      // animated Flutter splash on web to avoid showing two different screens.
      // Keep the native splash for Android and iOS.
      home: switch (resolvePageClockInitialDestination(
        isAuthenticated: isAuthenticated,
        onboardingCompleted: onboardingCompleted,
        isWeb: kIsWeb,
      )) {
        PageClockInitialDestination.workspace => const MainNavigationShell(),
        PageClockInitialDestination.onboarding => const OnboardingScreen(),
        PageClockInitialDestination.splash => const SplashScreen(),
      },
    );
  }
}

// -------------------------------------------------------------
// Fast, Elegant Splash Screen (< 1.2s fluid handoff)
// -------------------------------------------------------------
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _fadeAnimation;
  late Animation<double> _scaleAnimation;
  late Animation<double> _glowPulse;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    );

    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _animController, curve: const Interval(0.0, 0.5, curve: Curves.easeOutCubic)),
    );

    _scaleAnimation = Tween<double>(begin: 0.94, end: 1.0).animate(
      CurvedAnimation(parent: _animController, curve: const Interval(0.0, 0.7, curve: Curves.easeOutCubic)),
    );

    _glowPulse = TweenSequence<double>([
      TweenSequenceItem(tween: Tween<double>(begin: 0.15, end: 0.45).chain(CurveTween(curve: Curves.easeInOut)), weight: 50),
      TweenSequenceItem(tween: Tween<double>(begin: 0.45, end: 0.25).chain(CurveTween(curve: Curves.easeInOut)), weight: 50),
    ]).animate(_animController);

    _animController.forward();

    Future.delayed(const Duration(milliseconds: 1150), () {
      if (mounted) {
        Navigator.of(context).pushReplacement(
          PageRouteBuilder(
            pageBuilder: (_, __, ___) => const MainNavigationShell(),
            transitionsBuilder: (_, animation, __, child) {
              return FadeTransition(opacity: animation, child: child);
            },
            transitionDuration: const Duration(milliseconds: 350),
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedBuilder(
            animation: _animController,
            builder: (context, _) {
              return Center(
                child: Container(
                  width: 320,
                  height: 320,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        colorScheme.primary.withOpacity(0.08 * _glowPulse.value),
                        colorScheme.primary.withOpacity(0.02 * _glowPulse.value),
                        Colors.transparent,
                      ],
                      stops: const [0.0, 0.6, 1.0],
                    ),
                  ),
                ),
              );
            },
          ),
          Center(
            child: AnimatedBuilder(
              animation: _animController,
              builder: (context, child) {
                return FadeTransition(
                  opacity: _fadeAnimation,
                  child: Transform.scale(
                    scale: _scaleAnimation.value,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 76,
                          height: 76,
                          decoration: BoxDecoration(
                            color: colorScheme.surface,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: colorScheme.outline,
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: colorScheme.shadow.withOpacity(0.16),
                                blurRadius: 24,
                                offset: const Offset(0, 10),
                              ),
                            ],
                          ),
                          child: Center(
                            child: PageClockBrandMark(
                              size: 58,
                              inkColor: colorScheme.onSurface,
                              accentColor: colorScheme.primary,
                            ),
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          'PageClock',
                          style: TextStyle(
                            color: colorScheme.onSurface,
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.5,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'READ · FOCUS · TRACK',
                          style: TextStyle(
                            color: colorScheme.onSurfaceVariant,
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1.2,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// Main Navigation Shell (Responsive Desktop Sidebar & Mobile Tabs)
// -------------------------------------------------------------
class MainNavigationShell extends ConsumerStatefulWidget {
  const MainNavigationShell({super.key});

  @override
  ConsumerState<MainNavigationShell> createState() => _MainNavigationShellState();
}

class _MainNavigationShellState extends ConsumerState<MainNavigationShell>
    with WidgetsBindingObserver {
  bool _updateCheckInProgress = false;
  String? _promptedReleaseTag;
  Timer? _automaticSyncTimer;
  void _startAutomaticSyncTimer() {
    _automaticSyncTimer?.cancel();
    _automaticSyncTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (mounted) unawaited(ref.read(syncCoordinatorProvider.notifier).sync());
    });
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startAutomaticSyncTimer();
      unawaited(_checkAutoUpdate());
      unawaited(ref.read(syncCoordinatorProvider.notifier).sync());
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive || state == AppLifecycleState.detached) {
      _automaticSyncTimer?.cancel();
      _automaticSyncTimer = null;
    }
  }
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startAutomaticSyncTimer();
    NotificationService.setTimerActionHandler(_handleTimerNotificationAction);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAutoUpdate();
      final settings = ref.read(settingsProvider);
      NotificationService.syncTimer(ref.read(stopwatchProvider), settings);
      NotificationService.scheduleDailyReminder(settings);
    });
  }

  Future<void> _handleTimerNotificationAction(String action) async {
    final stopwatch = ref.read(stopwatchProvider.notifier);
    switch (action) {
      case 'pause':
        await stopwatch.pause();
        break;
      case 'resume':
        await stopwatch.resume();
        break;
      case 'stop':
        await stopwatch.stop(minSessionDurationMs: 0, forceSave: true);
        break;
    }
  }

  Future<void> _checkAutoUpdate() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android ||
        _updateCheckInProgress) return;
    _updateCheckInProgress = true;
    try {
      final active = await ref.read(sessionRepositoryProvider).getActiveSession();
      if (active != null) return;

      final update = await AppUpdateService().checkForUpdate();
      final release = update.releaseInfo;
      if (!mounted || !update.hasUpdate || release == null ||
          release.tagName == _promptedReleaseTag) return;
      final activeAfterCheck =
          await ref.read(sessionRepositoryProvider).getActiveSession();
      if (!mounted || activeAfterCheck != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      _promptedReleaseTag = release.tagName;
      await UpdateDialog.show(context, release);
    } catch (error) {
      debugPrint('Automatic update check failed: $error');
    } finally {
      _updateCheckInProgress = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _automaticSyncTimer?.cancel();
    _automaticSyncTimer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the authenticated sync coordinator alive in the application shell.
    // It otherwise remains lazy and can never push sessions if no screen reads it.
    ref.watch(syncCoordinatorProvider);
    ref.listen(sessionsStreamProvider, (previous, next) {
      if (next.hasValue) {
        ref.read(syncCoordinatorProvider.notifier).sync();
      }
    });
    final currentTab = MainTab.fromIndex(ref.watch(mainTabNavigationIndexProvider));
    final sessionsAsync = ref.watch(sessionsStreamProvider);
    final sessions = sessionsAsync.value ?? const <ReadingSession>[];
    final settings = ref.watch(settingsProvider);
    final stopwatchState = ref.watch(stopwatchProvider);
    final authUser = ref.watch(authControllerProvider.select((state) => state.user));
    final friendUnreadCount = authUser != null
        ? ref.watch(friendUnreadProvider).totalBadgeCount
        : 0;
    final colors = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final isDesktop = width >= 1120;
    final isTablet = width >= 720 && width < 1120;

    void navigateToTab(MainTab tab) {
      final strictFocus = ref.read(settingsProvider).pomodoroStrictFocus;
      final isRunning = ref.read(stopwatchProvider).isRunning;
      if (strictFocus && isRunning && tab != MainTab.timer) {
        if (ref.read(mainTabNavigationIndexProvider) != MainTab.timer.index) {
          ref.read(mainTabNavigationIndexProvider.notifier).state =
              MainTab.timer.index;
        }
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(
              'Strict Focus active — pause or finish session to switch tabs',
            ),
          ),
        );
        return;
      }
      ref.read(mainTabNavigationIndexProvider.notifier).state = tab.index;
    }

    void openInbox() {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const ClientInbox()),
      );
    }

    void openFriends() {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const FriendsScreen()),
      );
    }

    void openSocialSheet() {
      showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.notifications_outlined),
                title: const Text('Notifications'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  openInbox();
                },
              ),
              ListTile(
                leading: const Icon(Icons.people_outline),
                title: const Text('Friends & chat'),
                trailing: friendUnreadCount > 0
                    ? _UnreadBadge(count: friendUnreadCount, colors: colors)
                    : null,
                onTap: () {
                  Navigator.pop(sheetContext);
                  openFriends();
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    }

    void openProfile() {
      if (!CloudConfig.isEnabled || authUser != null) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ClientProfileScreen(
              sessions: sessions,
              settings: settings,
              onOpenSettings: () {
                Navigator.of(context).pop();
                navigateToTab(MainTab.settings);
              },
            ),
          ),
        );
      } else {
        showSignInDialog(context);
      }
    }

    void toggleTheme() {
      final currentTheme = ref.read(appThemeIdProvider);
      final nextTheme = currentTheme.dashboardCounterpart;
      unawaited(
        ref.read(settingsProvider.notifier).update(
          (currentSettings) => currentSettings.copyWith(
            themeId: nextTheme.storageId,
          ),
        ),
      );
    }

    final screens = [
      DashboardScreen(
        sessions: sessions,
        settings: settings,
        stopwatchState: stopwatchState,
        onNavigate: (index) => navigateToTab(MainTab.fromIndex(index)),
        onToggleTheme: toggleTheme,
        currentUser: authUser,
        onOpenProfile: openProfile,
      ),
      const TogglTimerScreen(),
      CalendarScreen(sessions: sessions),
      ReportsScreen(sessions: sessions),
      const TogglSettingsScreen(),
    ];
    final selectedIndex = currentTab.index;
    final pageStack = FriendMessageNotifier(
      child: IndexedStack(index: selectedIndex, children: screens),
    );

    if (isDesktop) {
      return Scaffold(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        body: Row(
          children: [
            Container(
              width: 248,
              decoration: BoxDecoration(
                color: colors.surface,
                border: Border(
                  right: BorderSide(color: colors.outline.withOpacity(.75)),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(18, 24, 18, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      PageClockBrandMark(
                        size: 44,
                        inkColor: colors.onSurface,
                        accentColor: colors.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            RichText(
                              text: TextSpan(
                                style: TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -0.8,
                                  color: colors.onSurface,
                                ),
                                children: [
                                  const TextSpan(text: 'Page'),
                                  TextSpan(text: 'Clock', style: TextStyle(color: colors.primary)),
                                ],
                              ),
                            ),
                            Text(
                              'READ · FOCUS · TRACK',
                              style: TextStyle(
                                fontSize: 8,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.2,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 36),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'WORKSPACE',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.4,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 14),
                          _buildSidebarItem(
                            MainTab.dashboard.label,
                            MainTab.dashboard.selectedIcon,
                            currentTab == MainTab.dashboard,
                            colors,
                            () => navigateToTab(MainTab.dashboard),
                          ),
                          _buildSidebarItem(
                            MainTab.timer.label,
                            MainTab.timer.icon,
                            currentTab == MainTab.timer,
                            colors,
                            () => navigateToTab(MainTab.timer),
                          ),
                          if (authUser != null)
                            _buildSidebarItem(
                              'Notifications',
                              Icons.notifications_outlined,
                              false,
                              colors,
                              openInbox,
                            ),
                          _buildSidebarItem(
                            MainTab.calendar.label,
                            MainTab.calendar.icon,
                            currentTab == MainTab.calendar,
                            colors,
                            () => navigateToTab(MainTab.calendar),
                          ),
                          _buildSidebarItem(
                            MainTab.reports.label,
                            MainTab.reports.icon,
                            currentTab == MainTab.reports,
                            colors,
                            () => navigateToTab(MainTab.reports),
                          ),
                          if (authUser != null)
                            _buildSidebarItem(
                              'Friends & chat',
                              Icons.people_outline,
                              false,
                              colors,
                              openFriends,
                              badgeCount: friendUnreadCount,
                            ),
                          _buildSidebarItem(
                            MainTab.settings.label,
                            MainTab.settings.icon,
                            currentTab == MainTab.settings,
                            colors,
                            () => navigateToTab(MainTab.settings),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1440),
                  child: SizedBox.expand(child: pageStack),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (isTablet) {
      return Scaffold(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: selectedIndex,
              onDestinationSelected: (index) => navigateToTab(MainTab.fromIndex(index)),
              labelType: NavigationRailLabelType.selected,
              minWidth: 78,
              backgroundColor: colors.surface,
              selectedIconTheme: IconThemeData(color: colors.primary),
              unselectedIconTheme: IconThemeData(color: colors.onSurfaceVariant),
              selectedLabelTextStyle: TextStyle(
                color: colors.primary,
                fontSize: 10,
                fontWeight: FontWeight.w800,
              ),
              unselectedLabelTextStyle: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 10,
              ),
              leading: Padding(
                padding: const EdgeInsets.only(bottom: 26, top: 8),
                child: PageClockBrandMark(
                  size: 44,
                  inkColor: colors.onSurface,
                  accentColor: colors.primary,
                ),
              ),
              trailing: authUser == null
                  ? null
                  : Expanded(
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: 'Notifications',
                                onPressed: openInbox,
                                icon: Icon(
                                  Icons.notifications_outlined,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 6),
                              IconButton(
                                tooltip: 'Friends & chat',
                                onPressed: openFriends,
                                icon: Badge(
                                  isLabelVisible: friendUnreadCount > 0,
                                  backgroundColor: colors.primary,
                                  textColor: colors.onPrimary,
                                  label: Text(
                                    friendUnreadCount > 99 ? '99+' : '$friendUnreadCount',
                                  ),
                                  child: Icon(
                                    Icons.people_outline,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
              destinations: MainTab.values
                  .map(
                    (tab) => NavigationRailDestination(
                      icon: Icon(tab.icon),
                      selectedIcon: Icon(tab.selectedIcon),
                      label: Text(tab.label),
                    ),
                  )
                  .toList(),
            ),
            VerticalDivider(width: 1, color: colors.outline.withOpacity(.75)),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1440),
                  child: SizedBox.expand(child: pageStack),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final mobileDestinations = [
      ...MainTab.values.map(
        (tab) => NavigationDestination(
          icon: Icon(tab.icon),
          selectedIcon: Icon(tab.selectedIcon),
          label: tab.label,
        ),
      ),
      if (authUser != null)
        NavigationDestination(
          icon: Badge(
            isLabelVisible: friendUnreadCount > 0,
            backgroundColor: colors.primary,
            textColor: colors.onPrimary,
            label: Text(friendUnreadCount > 99 ? '99+' : '$friendUnreadCount'),
            child: const Icon(Icons.people_outline),
          ),
          selectedIcon: const Icon(Icons.people_rounded),
          label: 'Social',
        ),
    ];

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: pageStack,
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedIndex,
        onDestinationSelected: (index) {
          if (authUser != null && index == MainTab.values.length) {
            openSocialSheet();
            return;
          }
          navigateToTab(MainTab.fromIndex(index));
        },
        height: 72,
        labelBehavior: authUser != null
            ? NavigationDestinationLabelBehavior.onlyShowSelected
            : NavigationDestinationLabelBehavior.alwaysShow,
        backgroundColor: colors.surface,
        indicatorColor: colors.primary.withOpacity(.13),
        destinations: mobileDestinations,
      ),
    );
  }

  Widget _buildSidebarItem(
    String title,
    IconData icon,
    bool selected,
    ColorScheme colors,
    VoidCallback onTap, {
    int badgeCount = 0,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected ? colors.primary.withOpacity(.13) : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: SizedBox(
            height: 46,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13),
              child: Row(
                children: [
                  Icon(
                    icon,
                    size: 19,
                    color: selected ? colors.primary : colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                        color: selected ? colors.onSurface : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (badgeCount > 0) _UnreadBadge(count: badgeCount, colors: colors),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UnreadBadge extends StatelessWidget {
  final int count;
  final ColorScheme colors;

  const _UnreadBadge({required this.count, required this.colors});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      constraints: const BoxConstraints(minWidth: 20),
      decoration: BoxDecoration(
        color: colors.primary,
        borderRadius: BorderRadius.circular(10),
      ),
      alignment: Alignment.center,
      child: Text(
        count > 99 ? '99+' : '$count',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w800,
          color: colors.onPrimary,
          height: 1.1,
        ),
      ),
    );
  }
}
