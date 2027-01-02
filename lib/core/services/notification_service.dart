import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../engine/stopwatch_engine.dart';
import '../settings/app_settings.dart';

class NotificationService {
  NotificationService._();

  static final NotificationService instance = NotificationService._();

  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static const _timerId = 4242;
  static const _reminderId = 4243;
  static const _pomodoroId = 4244;
  static const _pomodoroDeadlineId = 1007;
  static const _msgIdBase = 100000;
  static const _reqIdBase = 200000;
  static const _alertRange = 50000;
  static int _nextMsgId = 0;
  static int _nextReqId = 0;
  static final Set<int> _activeFriendAlertIds = {};
  static const _incomingCallId = 300001;
  static const String friendMessagesChannelId = 'pageclock_friend_messages_v2';
  static const String friendRequestsChannelId = 'pageclock_friend_requests_v1';
  static const String incomingCallsChannelId = 'pageclock_incoming_calls_v1';
  static bool _initialized = false;
  static bool _timezoneReady = false;
  static String? _lastTimerState;
  static DateTime? _lastTimerPermissionCheckAt;
  static const _timerPermissionRecheckInterval = Duration(seconds: 10);
  static String? _pendingAction;
  static Future<void> Function(String action)? _actionHandler;

  static bool get _android =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<void> initialize() async {
    if (!_android || _initialized) return;
    await _plugin.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveNotificationResponse: _onResponse,
    );
    _initialized = true;
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
      await android.createNotificationChannel(
        const AndroidNotificationChannel(
          friendMessagesChannelId,
          'Friend messages',
          description: 'Alerts when a friend sends you a private message.',
          importance: Importance.high,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
        ),
      );
      await android.createNotificationChannel(
        const AndroidNotificationChannel(
          friendRequestsChannelId,
          'Friend requests',
          description: 'Alerts when someone sends you a friend request.',
          importance: Importance.high,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
        ),
      );
      await android.createNotificationChannel(
        const AndroidNotificationChannel(
          incomingCallsChannelId,
          'Incoming audio calls',
          description: 'Full-screen alerts for incoming PageClock audio calls.',
          importance: Importance.max,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
        ),
      );
    }
    final launch = await _plugin.getNotificationAppLaunchDetails();
    final action = launch?.notificationResponse?.actionId;
    if (launch?.didNotificationLaunchApp == true &&
        _validAction(action)) {
      _pendingAction = action;
    }
  }

  static bool _validAction(String? action) =>
      action == 'pause' || action == 'resume' || action == 'stop';

  static void setTimerActionHandler(
    Future<void> Function(String action) handler,
  ) {
    _actionHandler = handler;
    final pending = _pendingAction;
    if (pending != null) {
      _pendingAction = null;
      handler(pending);
    }
  }

  static void _onResponse(NotificationResponse response) {
    final action = response.actionId;
    if (!_validAction(action)) return;
    final handler = _actionHandler;
    if (handler == null) {
      _pendingAction = action;
    } else {
      handler(action!);
    }
  }

  static Future<bool> requestPermission() async {
    if (!_android || !_initialized) return false;
    final plugin = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (plugin == null) return false;
    final requested = await plugin.requestNotificationsPermission();
    if (requested == true) return true;
    return await plugin.areNotificationsEnabled() ?? requested ?? false;
  }

  static Future<void> syncTimer(
    StopwatchState state,
    AppSettings settings,
  ) async {
    if (!_android || !_initialized) return;
    final plugin = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (plugin == null) return;

    final session = state.currentSession;
    final enabled = settings.notificationsEnabled &&
        settings.runningTimerNotification &&
        session != null &&
        state.status != StopwatchStatus.idle;
    final signature = enabled
        ? '${session.id}:${state.status.index}:${session.note ?? ''}:${session.subjectId ?? ''}'
        : 'inactive';
    if (!enabled) {
      if (_lastTimerState != signature) {
        await plugin.stopForegroundService();
        _lastTimerState = signature;
      }
      return;
    }

    // Timer state emits four times per second. Recheck OS permission at a
    // bounded interval so external permission changes are detected without
    // issuing a platform-channel request on every ticker update.
    final now = DateTime.now();
    final deniedSignature = 'permission-denied:$signature';
    final hasActiveNotification = _lastTimerState == signature;
    final hasDeniedCache = _lastTimerState == deniedSignature;
    final permissionCheckDue = !hasActiveNotification &&
            !hasDeniedCache ||
        _lastTimerPermissionCheckAt == null ||
        now.difference(_lastTimerPermissionCheckAt!) >=
            _timerPermissionRecheckInterval;
    if (!permissionCheckDue) return;

    _lastTimerPermissionCheckAt = now;
    if (await plugin.areNotificationsEnabled() == false) {
      _lastTimerState = deniedSignature;
      return;
    }
    if (hasActiveNotification) return;

    final running = state.status == StopwatchStatus.running;
    final project = session.subjectId?.trim().isNotEmpty == true
        ? session.subjectId!.trim()
        : 'Focus session';
    final note = session.note?.trim() ?? '';
    final title = running ? 'PageClock • Focus running' : 'PageClock • Paused';
    final body = running
        ? (note.isEmpty ? project : '$note • $project')
        : 'Paused • ${_formatElapsed(state.elapsedMs)} • $project';
    final details = AndroidNotificationDetails(
      'pageclock_running_timer',
      'Running focus timer',
      channelDescription: 'Ongoing PageClock focus timer controls.',
      importance: Importance.low,
      priority: Priority.low,
      category: AndroidNotificationCategory.service,
      ongoing: true,
      autoCancel: false,
      onlyAlertOnce: true,
      showWhen: true,
      usesChronometer: running,
      when: running
          ? DateTime.now().millisecondsSinceEpoch - state.elapsedMs
          : null,
      actions: <AndroidNotificationAction>[
        AndroidNotificationAction(
          running ? 'pause' : 'resume',
          running ? 'Pause' : 'Resume',
          showsUserInterface: true,
        ),
        AndroidNotificationAction('stop', 'Stop', showsUserInterface: true),
      ],
    );
    await plugin.startForegroundService(
      _timerId,
      title,
      body,
      notificationDetails: details,
    );
    _lastTimerState = signature;
  }

  static Future<void> showPomodoroComplete(
    AppSettings settings, {
    required String title,
    required String body,
  }) async {
    if (!_android ||
        !_initialized ||
        !settings.notificationsEnabled ||
        !settings.pomodoroNotificationsEnabled) {
      return;
    }
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null || await android.areNotificationsEnabled() == false) {
      return;
    }
    await _plugin.show(
      _pomodoroId,
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'pageclock_pomodoro',
          'Pomodoro alerts',
          channelDescription: 'Focus and break completion notifications.',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          category: AndroidNotificationCategory.reminder,
          autoCancel: true,
        ),
      ),
    );
  }

  /// A local alert for messages fetched while PageClock is running.
  /// Background/terminated delivery requires a server push transport (FCM).
  static Future<void> showClientMessage({required String body, required String id}) async {
    if (!_android || !_initialized) return;
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null || await android.areNotificationsEnabled() == false) return;
    await _plugin.show(
      id.hashCode & 0x7fffffff,
      'New message from PageClock',
      body,
      const NotificationDetails(android: AndroidNotificationDetails(
        'pageclock_client_messages',
        'Client messages',
        channelDescription: 'Messages sent by PageClock administrators.',
        importance: Importance.high,
        priority: Priority.high,
        category: AndroidNotificationCategory.message,
      )),
    );
  }

  static Future<void> showIncomingCallAlert({
    required String callerName,
  }) async {
    if (!_android || !_initialized) return;
    if (!await areNotificationsEnabled()) return;
    final safeName = callerName.trim().isEmpty ? 'A friend' : callerName.trim();
    await _plugin.show(
      _incomingCallId,
      safeName,
      'Incoming audio call…',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          incomingCallsChannelId,
          'Incoming audio calls',
          channelDescription: 'Full-screen alerts for incoming PageClock audio calls.',
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
          category: AndroidNotificationCategory.call,
          visibility: NotificationVisibility.private,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: true,
        ),
      ),
    );
  }

  static Future<void> cancelIncomingCallAlert() async {
    if (!_android || !_initialized) return;
    await _plugin.cancel(_incomingCallId);
  }

  static Future<bool> areNotificationsEnabled() async {
    if (!_android || !_initialized) return false;
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return false;
    return await android.areNotificationsEnabled() ?? false;
  }

  static Future<void> showFriendMessageAlert({
    required String friendName,
  }) async {
    if (!_android || !_initialized) return;
    if (!await areNotificationsEnabled()) return;
    final safeName = friendName.trim().isEmpty ? 'a friend' : friendName.trim();
    final alertId = _msgIdBase + (_nextMsgId++ % _alertRange);
    _activeFriendAlertIds.add(alertId);
    if (_activeFriendAlertIds.length > 100) {
      _activeFriendAlertIds.remove(_activeFriendAlertIds.first);
    }
    await _plugin.show(
      alertId,
      'New message',
      'You have a message from $safeName',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          friendMessagesChannelId,
          'Friend messages',
          channelDescription: 'Alerts when a friend sends you a private message.',
          importance: Importance.high,
          priority: Priority.high,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
        ),
      ),
    );
  }

  static Future<void> showFriendRequestAlert({
    required String senderName,
    int? id,
  }) async {
    if (!_android || !_initialized) return;
    if (!await areNotificationsEnabled()) return;
    final safeName = senderName.trim().isEmpty ? 'Someone' : senderName.trim();
    final alertId = id ?? (_reqIdBase + (_nextReqId++ % _alertRange));
    _activeFriendAlertIds.add(alertId);
    if (_activeFriendAlertIds.length > 100) {
      _activeFriendAlertIds.remove(_activeFriendAlertIds.first);
    }
    await _plugin.show(
      alertId,
      'New friend request',
      '$safeName sent you a friend request',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          friendRequestsChannelId,
          'Friend requests',
          channelDescription: 'Alerts when someone sends you a friend request.',
          importance: Importance.high,
          priority: Priority.high,
          playSound: true,
          sound: RawResourceAndroidNotificationSound('calm'),
          category: AndroidNotificationCategory.social,
          visibility: NotificationVisibility.private,
        ),
      ),
    );
  }

  static Future<void> scheduleDailyReminder(AppSettings settings) async {
    if (!_android || !_initialized) return;
    if (!settings.notificationsEnabled || !settings.smartDailyReminder) {
      await cancelDailyReminder();
      return;
    }
    await _ensureTimezone();
    final now = tz.TZDateTime.now(tz.local);
    var scheduled = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      settings.dailyReminderHour,
      settings.dailyReminderMinute,
    );
    if (!scheduled.isAfter(now)) {
      scheduled = tz.TZDateTime(
        tz.local,
        now.year,
        now.month,
        now.day + 1,
        settings.dailyReminderHour,
        settings.dailyReminderMinute,
      );
    }
    await _plugin.zonedSchedule(
      _reminderId,
      'Time for a reading session',
      'Take a few minutes to focus with PageClock.',
      scheduled,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'pageclock_daily_reminder',
          'Daily reading reminder',
          channelDescription: 'Your scheduled PageClock reminder.',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          category: AndroidNotificationCategory.reminder,
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.time,
    );
  }

  static Future<void> _ensureTimezone() async {
    if (_timezoneReady) return;
    tzdata.initializeTimeZones();
    final timezoneInfo = await FlutterTimezone.getLocalTimezone();
    tz.setLocalLocation(tz.getLocation(timezoneInfo.identifier));
    _timezoneReady = true;
  }

  static Future<void> cancelDailyReminder() async {
    if (_initialized) await _plugin.cancel(_reminderId);
  }

  int _pomodoroScheduleGen = 0;

  Future<void> schedulePomodoroDeadline({
    required int deadlineUtcMs,
    required bool isBreak,
    String? breakLabel,
    bool notificationsEnabled = true,
    bool pomodoroNotificationsEnabled = true,
  }) async {
    final gen = ++_pomodoroScheduleGen;
    if (!_android || !_initialized) return;
    if (!notificationsEnabled || !pomodoroNotificationsEnabled) {
      await cancelPomodoroDeadline();
      return;
    }
    try {
      final android = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android == null || await android.areNotificationsEnabled() == false) {
        return;
      }
      if (gen != _pomodoroScheduleGen) return;
      await _ensureTimezone();
      if (gen != _pomodoroScheduleGen) return;
      final scheduled = tz.TZDateTime.fromMillisecondsSinceEpoch(
        tz.local,
        deadlineUtcMs,
      );
      if (!scheduled.isAfter(tz.TZDateTime.now(tz.local))) return;
      final isLong = breakLabel?.toLowerCase().contains('long') == true;
      final title = isBreak ? 'Break complete' : 'Focus session complete';
      final body = isBreak
          ? 'Ready for another focus session?'
          : 'Time for a ${isLong ? 'long' : 'short'} break.';
      await _plugin.zonedSchedule(
        _pomodoroDeadlineId,
        title,
        body,
        scheduled,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'pageclock_pomodoro',
            'Pomodoro alerts',
            channelDescription: 'Focus and break completion notifications.',
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.reminder,
            autoCancel: true,
          ),
        ),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      );
    } catch (e) {
      debugPrint('[NotificationService] schedulePomodoroDeadline failed: $e');
    }
  }

  Future<void> cancelPomodoroDeadline() async {
    _pomodoroScheduleGen++;
    if (!_android || !_initialized) return;
    try {
      await _plugin.cancel(_pomodoroDeadlineId);
    } catch (e) {
      debugPrint('[NotificationService] cancelPomodoroDeadline failed: $e');
    }
  }

  static Future<void> disableNotifications() async {
    if (!_initialized) return;
    _lastTimerState = 'inactive';
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    await android?.stopForegroundService();
    await _plugin.cancel(_reminderId);
    await _plugin.cancel(_pomodoroId);
    await _plugin.cancel(_pomodoroDeadlineId);
    for (final id in _activeFriendAlertIds.toList()) {
      await _plugin.cancel(id);
    }
    _activeFriendAlertIds.clear();
  }

  static String _formatElapsed(int milliseconds) {
    final d = Duration(milliseconds: milliseconds);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    return h > 0
        ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        : '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}
