import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/engine/stopwatch_engine.dart';
import '../../core/services/completion_sound_service.dart';
import '../../core/services/notification_service.dart';
import '../../core/services/push_token_service.dart';
import '../../core/settings/app_settings.dart';
import '../calls/call_controller.dart';
import 'chat_theme.dart';
import 'friend_unread_provider.dart';

/// Listens for incoming friend chat messages and friend requests and raises a
/// privacy-safe alert with a calm chime. Never displays message bodies in
/// notifications.
class FriendMessageNotifier extends StatefulWidget {
  final Widget child;
  const FriendMessageNotifier({super.key, required this.child});

  @override
  State<FriendMessageNotifier> createState() => _FriendMessageNotifierState();
}

class _FriendMessageNotifierState extends State<FriendMessageNotifier>
    with WidgetsBindingObserver {
  RealtimeChannel? _channel;
  StreamSubscription<AuthState>? _authSub;
  String? _userId;
  bool _appResumed = true;
  static const int _maxSeenEntries = 500;
  static const Duration _nameCacheTtl = Duration(seconds: 60);
  final Set<String> _seenIds = {};
  final Set<String> _seenRequestKeys = {};
  final Map<String, ({String name, DateTime at})> _nameCache = {};
  DateTime? _lastWebAudioPrepare;
  DateTime? _lastChimeAt;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null) _appResumed = state == AppLifecycleState.resumed;
    _listenAuthChanges();
  }

  void _listenAuthChanges() {
    try {
      _authSub ??= Supabase.instance.client.auth.onAuthStateChange.listen((_) {
        if (mounted) _syncSubscription();
      });
    } catch (_) {
      // Safe no-op if Supabase is not initialized (e.g., widget tests).
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasResumed = _appResumed;
    _appResumed = state == AppLifecycleState.resumed;
    if (_appResumed && !wasResumed && _userId != null) {
      unawaited(_markAllDelivered());
    }
  }

  Future<void> _markAllDelivered() async {
    try {
      await Supabase.instance.client.rpc('friend_chat_mark_delivered_all');
    } catch (_) {
      // Safe no-op before migration 0020 is applied.
    }
  }

  Future<void> _markDelivered(String messageId) async {
    try {
      await Supabase.instance.client.rpc(
        'friend_chat_mark_delivered',
        params: {'p_message_ids': [messageId]},
      );
    } catch (_) {
      // Safe no-op before migration 0020 is applied.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSubscription();
  }

  bool _notificationsEnabled() {
    if (!mounted) return false;
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final settings = container.read(settingsProvider);
      if (!settings.notificationsEnabled) return false;
      final stopwatch = container.read(stopwatchProvider);
      if (settings.pomodoroStrictFocus && stopwatch.isRunning) {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _prepareWebAudio() {
    if (!kIsWeb) return;
    final now = DateTime.now();
    // Retry periodically so tab backgrounding or an earlier blocked gesture recovers.
    if (_lastWebAudioPrepare != null &&
        now.difference(_lastWebAudioPrepare!) < const Duration(seconds: 5)) {
      return;
    }
    _lastWebAudioPrepare = now;
    CompletionSoundService.prepareFromUserGesture();
  }

  bool _canPlayChime() {
    final now = DateTime.now();
    if (_lastChimeAt != null &&
        now.difference(_lastChimeAt!) < const Duration(milliseconds: 1200)) {
      return false;
    }
    _lastChimeAt = now;
    return true;
  }

  void _syncSubscription() {
    String? uid;
    try {
      uid = Supabase.instance.client.auth.currentUser?.id;
    } catch (_) {
      return;
    }
    if (uid == _userId) return;
    _unsubscribe();
    _seenIds.clear();
    _seenRequestKeys.clear();
    _nameCache.clear();
    _lastChimeAt = null;
    _userId = uid;
    _safeUnreadNotifier()?.reset();
    if (uid == null) {
      return;
    }

    _safeUnreadNotifier()?.refreshFromServer();
    unawaited(_markAllDelivered());

    PushTokenService.initializeAndSync(
      notificationsEnabled: _notificationsEnabled(),
    );

    _channel = Supabase.instance.client
        .channel('friend-msg-alerts-$uid')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'friend_chat_messages',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'recipient',
            value: uid,
          ),
          callback: (payload) => _onIncoming(payload.newRecord),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'friend_chat_messages',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'recipient',
            value: uid,
          ),
          callback: (payload) {
            final newRec = payload.newRecord;
            final oldRec = payload.oldRecord;
            if (newRec['deleted_at'] != null && oldRec['deleted_at'] == null) {
              _safeUnreadNotifier()?.refreshFromServer();
            }
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'friend_links',
          callback: (payload) => _onIncomingFriendRequest(payload.newRecord),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'friend_links',
          callback: (payload) => _onIncomingFriendRequest(
            payload.newRecord,
            oldRecord: payload.oldRecord,
          ),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'friend_links',
          callback: (payload) => _onFriendLinkDeleted(payload.oldRecord),
        )
        .subscribe();
  }

  String? _activeFriendId() {
    if (!mounted) return null;
    try {
      return ProviderScope.containerOf(context, listen: false)
          .read(friendUnreadProvider)
          .activeFriendId;
    } catch (_) {
      return null;
    }
  }

  void _onFriendLinkDeleted(Map<String, dynamic> oldRecord) {
    final myUserId = _userId;
    if (myUserId == null) return;
    final userA = oldRecord['user_a'] as String?;
    final userB = oldRecord['user_b'] as String?;
    if (userA != null || userB != null) {
      if (userA != myUserId && userB != myUserId) return;
    }
    _safeUnreadNotifier()?.refreshFromServer();
  }

  Future<String> _lookupDisplayName(String userId, String fallback) async {
    final reqUid = _userId;
    final cached = _nameCache[userId];
    final now = DateTime.now();
    if (cached != null && now.difference(cached.at) < _nameCacheTtl) {
      return cached.name;
    }
    try {
      final row = await Supabase.instance.client
          .from('friend_profiles')
          .select('display_name')
          .eq('user_id', userId)
          .maybeSingle();
      final fetched = (row?['display_name'] as String?)?.trim();
      if (fetched != null && fetched.isNotEmpty && _userId == reqUid) {
        _nameCache[userId] = (name: fetched, at: now);
        return fetched;
      }
    } catch (_) {}
    return fallback;
  }

  Future<String> _lookupRequestSenderName(String userId, String fallback) async {
    try {
      final rows = List<Map<String, dynamic>>.from(
        await Supabase.instance.client.rpc('friend_requests_view') as List,
      );
      for (final r in rows) {
        if (r['user_id'] == userId) {
          final name = (r['display_name'] as String?)?.trim();
          if (name != null && name.isNotEmpty) return name;
          final code = (r['friend_code'] as String?)?.trim();
          if (code != null && code.isNotEmpty) return code;
        }
      }
    } catch (_) {}
    return _lookupDisplayName(userId, fallback);
  }

  FriendUnreadNotifier? _safeUnreadNotifier() {
    if (!mounted) return null;
    try {
      return ProviderScope.containerOf(context, listen: false)
          .read(friendUnreadProvider.notifier);
    } catch (_) {
      return null;
    }
  }

  Future<void> _onIncoming(Map<String, dynamic> record) async {
    final uid = _userId;
    if (uid == null) return;
    final id = record['id'] as String?;
    final sender = record['sender'] as String?;
    if (id == null || sender == null || !_seenIds.add(id)) return;
    if (_seenIds.length > _maxSeenEntries) {
      _seenIds.remove(_seenIds.first);
    }
    // Immediately ACK delivered_at (double tick ✓✓) for the sender.
    unawaited(_markDelivered(id));
    // Always update unread count badge even if alerts are muted or app is paused.
    _safeUnreadNotifier()?.incrementFrom(sender);
    if (_activeFriendId() == sender) return;
    if (CallController.instance.hasActiveCall) return;
    if (!_notificationsEnabled()) return;
    if (await ChatLocalPreferences.isFriendMuted(sender)) return;
    if (_isAndroid && !_appResumed) return;

    final friendName = await _lookupDisplayName(sender, 'a friend');
    if (!mounted || _userId != uid) return;
    if (_activeFriendId() == sender) return;
    if (CallController.instance.hasActiveCall) return;
    if (!_notificationsEnabled()) return;
    if (await ChatLocalPreferences.isFriendMuted(sender)) return;

    if (_isAndroid) {
      await NotificationService.showFriendMessageAlert(friendName: friendName);
      return;
    }

    if (_canPlayChime()) {
      await CompletionSoundService.playCalmChime();
    }
    if (kIsWeb && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('You have a message from $friendName'),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _onIncomingFriendRequest(
    Map<String, dynamic> record, {
    Map<String, dynamic>? oldRecord,
  }) async {
    final myUserId = _userId;
    if (myUserId == null) return;
    final userA = record['user_a'] as String?;
    final userB = record['user_b'] as String?;
    if (userA != myUserId && userB != myUserId) return;
    if (record['status'] != 'pending') {
      // Non-pending update (accepted/declined/blocked) — keep request count synced across devices.
      _safeUnreadNotifier()?.refreshFromServer();
      return;
    }
    if (oldRecord != null && oldRecord['status'] == 'pending') return;
    final requester = record['requester'] as String?;
    if (requester == null || requester == myUserId) return;

    final updatedAt = (record['updated_at'] as String?) ?? '';
    final key = '$userA:$userB:$requester:$updatedAt';
    if (!_seenRequestKeys.add(key)) return;
    if (_seenRequestKeys.length > _maxSeenEntries) {
      _seenRequestKeys.remove(_seenRequestKeys.first);
    }
    _safeUnreadNotifier()?.refreshFromServer();
    if (CallController.instance.hasActiveCall) return;
    if (!_notificationsEnabled()) return;
    if (_isAndroid && !_appResumed) return;

    final senderName = await _lookupRequestSenderName(requester, 'Someone');
    if (!mounted || _userId != myUserId) return;
    if (CallController.instance.hasActiveCall) return;
    if (!_notificationsEnabled()) return;

    if (_isAndroid) {
      await NotificationService.showFriendRequestAlert(
        senderName: senderName,
      );
      return;
    }

    if (_canPlayChime()) {
      await CompletionSoundService.playCalmChime();
    }
    if (kIsWeb && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('$senderName sent you a friend request'),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  void _unsubscribe() {
    final ch = _channel;
    _channel = null;
    if (ch != null) {
      Supabase.instance.client.removeChannel(ch);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authSub?.cancel();
    _unsubscribe();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb) return widget.child;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _prepareWebAudio(),
      child: widget.child,
    );
  }
}
