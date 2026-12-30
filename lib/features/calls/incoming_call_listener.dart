import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/entities/call_event.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/completion_sound_service.dart';
import '../../core/services/push_token_service.dart';
import 'call_controller.dart';
import 'call_service.dart';
import 'call_visuals.dart';

/// Root-level incoming call coordinator mounted inside `MaterialApp.builder`.
///
/// Owns the SINGLE private `call-signal-<uid>` Realtime Broadcast channel
/// (forwarding `ringing` / `accept` / `busy` / `end` directly into
/// [CallController.instance]), bridges Android CallKit events (including
/// cold-start Accept), renders the alive full-screen incoming call screen, and
/// displays the modern dark-glass minimized floating call bar safely away from
/// the `AppBar` / Back button.
class IncomingCallListener extends StatefulWidget {
  const IncomingCallListener({super.key, required this.child});
  final Widget child;

  @override
  State<IncomingCallListener> createState() => _IncomingCallListenerState();
}

class _IncomingCallListenerState extends State<IncomingCallListener>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  RealtimeChannel? _channel;
  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<CallEvent?>? _callkitSub;
  Timer? _ringTimer;
  Timer? _autoTimeoutTimer;
  Timer? _resubscribeTimer;
  int _resubscribeAttempts = 0;
  DateTime? _lastTokenSyncAt;
  late final AnimationController _acceptPulse;
  bool _channelJoined = false;
  int _syncSeq = 0;

  String? _userId;
  String? _incomingCallId;
  String? _incomingRoomName;
  String _callerId = '';
  String _callerName = 'Friend';
  String? _callerAvatar;
  bool _appResumed = true;
  bool _handlingAccept = false;
  String? _pendingAcceptCallId;
  final Set<String> _handledCallIds = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _acceptPulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
      lowerBound: 0.96,
      upperBound: 1.06,
    );

    _appResumed =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed ||
            WidgetsBinding.instance.lifecycleState == null;

    PushTokenService.setForegroundCallHandler(_onFcmCallData);
    _syncTokenThrottled();
    _listenAuthChanges();
    _listenCallKitEvents();
    _syncChannel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkColdStartCalls();
    });
  }

  void _syncTokenThrottled() {
    final now = DateTime.now();
    if (_lastTokenSyncAt != null &&
        now.difference(_lastTokenSyncAt!) < const Duration(seconds: 60)) {
      return;
    }
    _lastTokenSyncAt = now;
    PushTokenService.syncCallPushToken();
  }

  @override
  Future<bool> didPopRoute() async {
    // Intercept Android Back while the full-screen incoming ring overlay is up
    // (PopScope inside MaterialApp.builder is above Navigator and has no effect).
    if (_incomingRoomName != null) {
      return true;
    }
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (_appResumed) {
      _syncTokenThrottled();
      _syncChannel(forceResubscribe: false);
      // If the in-app full-screen incoming UI is already visible, ensure no
      // stray CallKit heads-up Accept/Decline popup remains posted.
      if (_incomingRoomName != null) {
        CallService.hideCallKitPopup(
          _incomingCallId,
          roomName: _incomingRoomName,
        );
      }
      // If a call is active and neither the screen nor mini-bar is visible
      // (e.g. returning from locked screen after CallKit Accept), bring the
      // call screen right back so the user always sees their live call!
      final ctrl = CallController.instance;
      if (ctrl.hasActiveCall && !ctrl.isScreenVisible && !ctrl.isMinimized) {
        ctrl.restoreCallScreen();
      }
      _checkColdStartCalls();
    } else {
      _resubscribeTimer?.cancel();
    }
  }

  void _listenAuthChanges() {
    try {
      _authSub =
          Supabase.instance.client.auth.onAuthStateChange.listen((state) {
        final nextUid = state.session?.user.id;
        final isRefresh = state.event == AuthChangeEvent.tokenRefreshed;
        if (nextUid != _userId || isRefresh) {
          if (nextUid != null) {
            PushTokenService.syncCallPushToken();
          }
          _syncChannel(forceResubscribe: true);
        }
      });
    } catch (_) {}
  }

  void _listenCallKitEvents() {
    if (!CallService.isAndroid) return;
    _callkitSub = FlutterCallkitIncoming.onEvent.listen((event) {
      if (event == null) return;
      switch (event) {
        case CallEventActionCallIncoming(:final callKitParams):
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          final roomName = (extra['roomName'] as String?) ?? '';
          _handledCallIds.add(callKitParams.id);
          if (roomName.isNotEmpty) _handledCallIds.add(roomName);
          // If the in-app full-screen call UI is already showing for this call
          // (or user is already inside an active call for it), immediately hide
          // the duplicate CallKit heads-up Accept/Decline popup!
          final ctrl = CallController.instance;
          final sameInAppRing = _incomingRoomName != null &&
              (_incomingCallId == callKitParams.id ||
                  (roomName.isNotEmpty && _incomingRoomName == roomName));
          // Do NOT call hideCallKitPopup() for an active accepted call — incoming
          // and ongoing notifications share `callId.hashCode()` in CallKit, so
          // canceling would wipe out the persistent ongoing call notification!
          if (sameInAppRing && !ctrl.hasActiveCall) {
            CallService.hideCallKitPopup(callKitParams.id, roomName: roomName);
          }
        case CallEventActionCallAccept(:final callKitParams):
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          _acceptFromCallKit(extra, callKitParams.id);
        case CallEventActionCallDecline(:final callKitParams):
          // CRITICAL: flutter_callkit_incoming emits ACTION_CALL_DECLINE when
          // we programmatically dismiss an unaccepted ringing call during Accept!
          if (CallService.consumeSuppressedDecline(callKitParams.id)) {
            break;
          }
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          final roomName = (extra['roomName'] as String?) ?? '';
          final callerId = (extra['callerId'] as String?) ?? '';
          _stopRingingUi(dismissCallKit: false);
          if (roomName.isNotEmpty && callerId.isNotEmpty) {
            CallService.endCall(
              peerId: callerId,
              roomName: roomName,
              reason: 'declined',
            );
          }
        case CallEventActionCallEnded(:final callKitParams):
          if (CallService.consumeSuppressedEnd(callKitParams.id)) {
            break;
          }
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          final roomName = (extra['roomName'] as String?) ?? '';
          if (_incomingCallId == callKitParams.id) {
            _stopRingingUi(dismissCallKit: false);
          }
          final ctrl = CallController.instance;
          if (ctrl.hasActiveCall &&
              (ctrl.callId == callKitParams.id ||
                  (roomName.isNotEmpty && ctrl.roomName == roomName))) {
            // User tapped Hang Up on the persistent ongoing call notification.
            ctrl.hangUp(reason: 'ended');
          }
        case CallEventActionCallTimeout(:final id):
          if (_incomingCallId == id) {
            _stopRingingUi();
          }
        default:
          break;
      }
    });
  }

  Future<void> _checkColdStartCalls() async {
    if (!CallService.isAndroid || _handlingAccept) return;
    if (CallController.instance.hasActiveCall) return;
    try {
      final calls = await FlutterCallkitIncoming.activeCalls();
      for (final call in calls) {
        final extra = call.extra ?? const <String, dynamic>{};
        final roomName = (extra['roomName'] as String?) ?? '';
        final callerId = (extra['callerId'] as String?) ?? '';
        if (roomName.isEmpty || callerId.isEmpty) continue;
        final expiresAt = (extra['expiresAt'] as num?)?.toInt() ?? 0;
        if (expiresAt > 0 &&
            DateTime.now().millisecondsSinceEpoch > expiresAt + 5000) {
          await CallService.dismissCallKit(call.id);
          continue;
        }
        if (call.isAccepted) {
          await _acceptFromCallKit(extra, call.id);
          break;
        }
        // Unaccepted ringing call still live when user opened PageClock manually!
        // Dismiss CallKit quietly (suppressing its spurious DECLINE event) so
        // only the in-app full-screen ring plays (no double-ring sound!).
        if (_incomingRoomName == roomName) {
          await CallService.hideCallKitPopup(call.id, roomName: roomName);
          continue;
        }
        if (_incomingRoomName == null) {
          final ringCallId = (extra['callId'] as String?) ?? call.id;
          await CallService.dismissCallKit(
            call.id,
            suppressDeclineEvent: true,
            suppressEndEvent: true,
            roomName: roomName,
          );
          await _handleIncomingRing(
            {
              'callId': ringCallId,
              'roomName': roomName,
              'callerId': callerId,
              'callerName': (extra['callerName'] as String?) ??
                  call.nameCaller ??
                  'Friend',
              'callerAvatar':
                  (extra['callerAvatar'] as String?) ?? call.avatar ?? '',
              'expiresAt': expiresAt,
            },
            allowReentry: true,
          );
          break;
        }
      }
    } catch (_) {}
  }

  Future<void> _acceptFromCallKit(
    Map<String, dynamic> extra,
    String callId,
  ) async {
    if (_handlingAccept || _pendingAcceptCallId == callId) return;
    final roomName = (extra['roomName'] as String?) ?? '';
    final callerId = (extra['callerId'] as String?) ?? '';
    final callerName = (extra['callerName'] as String?) ?? 'Friend';
    final callerAvatar = (extra['callerAvatar'] as String?)?.trim();
    if (roomName.isEmpty || callerId.isEmpty) return;

    // Wait until Navigator is mounted before dismissing CallKit (cold-start fix).
    final navCtx = pageClockNavigatorKey.currentContext;
    if (navCtx == null || !navCtx.mounted) {
      if (!mounted) return;
      _pendingAcceptCallId = callId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _pendingAcceptCallId = null;
        if (mounted) _acceptFromCallKit(extra, callId);
      });
      return;
    }

    final ctrl = CallController.instance;
    if (ctrl.hasActiveCall) {
      // C2: Never send busy for the very same call we are already accepting/in!
      if (ctrl.callId == callId ||
          (roomName.isNotEmpty && ctrl.roomName == roomName)) {
        return;
      }
      await CallService.sendBusy(peerId: callerId, roomName: roomName);
      await CallService.dismissCallKit(callId, suppressDeclineEvent: true);
      return;
    }

    _handlingAccept = true;
    _handledCallIds.add(callId);
    _handledCallIds.add(roomName);
    _stopRingingUi(dismissCallKit: false);
    // CRITICAL: Do NOT call dismissCallKit() OR hideCallKitPopup() here!
    // In flutter_callkit_incoming 3.1.6, incoming and ongoing notifications
    // share `callId.hashCode()`. ACTION_CALL_ACCEPT already clears the
    // incoming banner and posts the persistent ongoing call notification +
    // phoneCall/microphone foreground service inside CallkitNotificationService.

    try {
      await ctrl.startOrJoinCall(
        context: navCtx,
        peerId: callerId,
        peerName: callerName,
        peerAvatarUrl:
            (callerAvatar != null && callerAvatar.isNotEmpty)
                ? callerAvatar
                : null,
        incomingRoomName: roomName,
        incomingCallId: callId,
        acceptedFromCallKit: true,
      );
    } finally {
      _handlingAccept = false;
    }
  }

  void _onFcmCallData(Map<String, dynamic> data) {
    final type = data['type'] as String?;
    if (type == 'incoming_call') {
      _handleIncomingRing({
        'callId': data['call_id'],
        'roomName': data['room_name'],
        'callerId': data['caller_id'],
        'callerName': data['caller_name'],
        'callerAvatar': data['caller_avatar'],
        'expiresAt': int.tryParse((data['expires_at'] as String?) ?? '') ?? 0,
      });
    } else if (type == 'call_ended' || type == 'cancel_call') {
      _handleEndSignal(
        {
          'callId': data['call_id'],
          'roomName': data['room_name'],
          'reason': data['reason'],
        },
        endActiveCall: true,
      );
    } else if (type == 'answered_elsewhere') {
      // Never terminate the active call on the very device that accepted it.
      _handleEndSignal(
        {
          'callId': data['call_id'],
          'roomName': data['room_name'],
        },
        endActiveCall: false,
      );
    }
  }

  Future<void> _syncChannel({bool forceResubscribe = false}) async {
    final SupabaseClient client;
    try {
      client = Supabase.instance.client;
    } catch (_) {
      return;
    }
    final session = client.auth.currentSession;
    final uid = session?.user.id ?? client.auth.currentUser?.id;
    final isHealthy = _channel != null &&
        _channelJoined &&
        client.realtime.isConnected;
    if (!forceResubscribe && uid == _userId && isHealthy) return;

    _resubscribeTimer?.cancel();
    final old = _channel;
    _channel = null;
    _channelJoined = false;
    if (old != null) {
      try {
        client.removeChannel(old);
      } catch (_) {}
    }
    _userId = uid;
    if (uid == null) {
      _stopRingingUi();
      if (CallController.instance.hasActiveCall) {
        CallController.instance.hangUp(reason: 'ended');
      }
      return;
    }

    // Explicitly pass the active user JWT before subscribing to a private channel.
    final seq = ++_syncSeq;
    final accessToken = session?.accessToken;
    if (accessToken != null && accessToken.isNotEmpty) {
      try {
        await client.realtime.setAuth(accessToken);
      } catch (_) {}
    }
    // Abort if disposed, signed out, or superseded by a newer _syncChannel call.
    if (!mounted || seq != _syncSeq || _userId != uid) return;

    final ctrl = CallController.instance;
    final channel = client
        .channel(
          CallService.signalChannelName(uid),
          opts: const RealtimeChannelConfig(private: true),
        )
        .onBroadcast(
          event: 'ring',
          callback: (raw) =>
              _handleIncomingRing(CallService.unwrapBroadcastPayload(raw)),
        )
        .onBroadcast(
          event: 'ringing',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            ctrl.onRingingAck(p['roomName'] as String?);
          },
        )
        .onBroadcast(
          event: 'accept',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            ctrl.onPeerAccepted(p['roomName'] as String?);
          },
        )
        .onBroadcast(
          event: 'busy',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            ctrl.onPeerBusy(p['roomName'] as String?);
          },
        )
        .onBroadcast(
          event: 'end',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            _handleEndSignal(p, endActiveCall: true);
          },
        )
        .onBroadcast(
          event: 'answered_elsewhere',
          callback: (raw) => _handleEndSignal(
            CallService.unwrapBroadcastPayload(raw),
            endActiveCall: false,
          ),
        );

    _channel = channel;
    channel.subscribe((status, error) {
      if (_channel != channel) return;
      if (status == RealtimeSubscribeStatus.subscribed) {
        _channelJoined = true;
        _resubscribeAttempts = 0;
      } else if (status == RealtimeSubscribeStatus.channelError ||
          status == RealtimeSubscribeStatus.timedOut ||
          status == RealtimeSubscribeStatus.closed) {
        _channelJoined = false;
        debugPrint('[IncomingCallListener] channel $status: $error');
        _resubscribeTimer?.cancel();
        if (!_appResumed) return;
        final delaySec = (3 << _resubscribeAttempts.clamp(0, 4)).clamp(3, 30);
        _resubscribeAttempts++;
        _resubscribeTimer = Timer(Duration(seconds: delaySec), () {
          if (mounted && _userId == uid && _appResumed) {
            _syncChannel(forceResubscribe: true);
          }
        });
      }
    });
  }

  Future<void> _handleIncomingRing(
    Map<String, dynamic> payload, {
    bool allowReentry = false,
  }) async {
    final callId = (payload['callId'] as String?) ?? '';
    final roomName = (payload['roomName'] as String?) ?? '';
    final callerId = (payload['callerId'] as String?) ?? '';
    if (roomName.isEmpty || callerId.isEmpty || callerId == _userId) return;

    final expiresAt = (payload['expiresAt'] as num?)?.toInt() ??
        (DateTime.now().millisecondsSinceEpoch + 35000);
    if (DateTime.now().millisecondsSinceEpoch > expiresAt) return;

    final dedupeKey = callId.isNotEmpty ? callId : roomName;
    if (allowReentry) {
      _handledCallIds.remove(dedupeKey);
    }
    if (!_handledCallIds.add(dedupeKey)) return;
    if (_handledCallIds.length > 200) {
      _handledCallIds.remove(_handledCallIds.first);
    }

    final ctrl = CallController.instance;
    if (ctrl.hasActiveCall) {
      if (ctrl.callId == dedupeKey ||
          (roomName.isNotEmpty && ctrl.roomName == roomName)) {
        return;
      }
      // Real glare handling: if calling this same friend simultaneously, lower
      // userId wins cleanly and we switch into their room.
      if (ctrl.peerId == callerId &&
          !ctrl.isIncoming &&
          _userId != null &&
          callerId.compareTo(_userId!) < 0) {
        await ctrl.switchForGlare(
          winningRoomName: roomName,
          winningCallId: dedupeKey,
        );
        return;
      }
      await CallService.sendBusy(peerId: callerId, roomName: roomName);
      return;
    }

    if (_incomingRoomName != null) {
      // Never send busy if this ring is a duplicate for the call already showing!
      if (_incomingRoomName == roomName || _incomingCallId == dedupeKey) {
        if (CallService.isAndroid) {
          unawaited(CallService.hideCallKitPopup(dedupeKey, roomName: roomName));
        }
        return;
      }
      await CallService.sendBusy(peerId: callerId, roomName: roomName);
      return;
    }

    var name = (payload['callerName'] as String?)?.trim() ?? '';
    var avatar = (payload['callerAvatar'] as String?)?.trim();
    if (name.isEmpty) name = 'Friend';
    if (avatar != null && avatar.isEmpty) avatar = null;

    if (CallService.isAndroid && !_appResumed) {
      // Cross-isolate guard: background FCM isolate may already be ringing!
      if (await CallService.isCallActiveInCallKit(dedupeKey, roomName: roomName)) {
        unawaited(CallService.sendRingingAck(peerId: callerId, roomName: roomName));
        return;
      }
      final shown = await CallService.showCallKitIncoming(
        callId: dedupeKey,
        roomName: roomName,
        callerId: callerId,
        callerName: name,
        callerAvatar: avatar,
        expiresAtMs: expiresAt,
      );
      if (!shown) {
        // Release dedupe key so a subsequent retry can still ring.
        _handledCallIds.remove(dedupeKey);
        return;
      }
      unawaited(CallService.sendRingingAck(peerId: callerId, roomName: roomName));
      return;
    }

    if (!mounted) {
      _handledCallIds.remove(dedupeKey);
      return;
    }
    // Foreground handoff: guarantee zero lingering CallKit heads-up Accept/Decline
    // popup when showing our in-app full-screen incoming call screen!
    if (CallService.isAndroid &&
        await CallService.isCallActiveInCallKit(dedupeKey, roomName: roomName)) {
      await CallService.dismissCallKit(
        dedupeKey,
        suppressDeclineEvent: true,
        roomName: roomName,
      );
      if (!mounted) return;
    }
    unawaited(CallService.sendRingingAck(peerId: callerId, roomName: roomName));
    setState(() {
      _incomingCallId = dedupeKey;
      _incomingRoomName = roomName;
      _callerId = callerId;
      _callerName = name;
      _callerAvatar = avatar;
    });

    CompletionSoundService.playCalmChime();
    _ringTimer?.cancel();
    _ringTimer = Timer.periodic(const Duration(milliseconds: 3500), (_) {
      if (_incomingRoomName != null) {
        CompletionSoundService.playCalmChime();
      }
    });

    final remainingMs =
        (expiresAt - DateTime.now().millisecondsSinceEpoch).clamp(3000, 35000);
    _autoTimeoutTimer?.cancel();
    _autoTimeoutTimer = Timer(Duration(milliseconds: remainingMs), () {
      _stopRingingUi();
    });
  }

  void _handleEndSignal(
    Map<String, dynamic> payload, {
    required bool endActiveCall,
  }) {
    final roomName = payload['roomName'] as String?;
    final callId = payload['callId'] as String?;
    final reason = payload['reason'] as String?;
    final ctrl = CallController.instance;
    final matchesActive = ctrl.hasActiveCall &&
        roomName != null &&
        roomName.isNotEmpty &&
        roomName == ctrl.roomName;

    // CRITICAL FIX: `answered_elsewhere` is sent to the accepting user's own
    // account to dismiss ringing on OTHER devices. It MUST NEVER hang up or
    // dismiss CallKit on the device that actually accepted the call!
    if (!endActiveCall && matchesActive) {
      return;
    }

    if (callId != null && callId.isNotEmpty) {
      CallService.dismissCallKit(callId, suppressDeclineEvent: true);
    }
    if (endActiveCall && matchesActive) {
      ctrl.onPeerEnded(roomName, reason);
    }
    if (_incomingRoomName == null) return;
    if (roomName != null &&
        roomName.isNotEmpty &&
        roomName != _incomingRoomName) {
      return;
    }
    _stopRingingUi();
  }

  void _stopRingingUi({bool dismissCallKit = true}) {
    _ringTimer?.cancel();
    _ringTimer = null;
    _autoTimeoutTimer?.cancel();
    _autoTimeoutTimer = null;
    CompletionSoundService.stopPreview();
    if (_acceptPulse.isAnimating) {
      _acceptPulse.stop();
      _acceptPulse.value = 1.0;
    }
    final oldId = _incomingCallId;
    final oldRoom = _incomingRoomName;
    if (dismissCallKit && (oldId != null || oldRoom != null)) {
      CallService.dismissCallKit(
        oldId,
        suppressDeclineEvent: true,
        roomName: oldRoom,
      );
    }
    if (mounted && _incomingRoomName != null) {
      setState(() {
        _incomingCallId = null;
        _incomingRoomName = null;
      });
    } else {
      _incomingCallId = null;
      _incomingRoomName = null;
    }
  }

  Future<void> _accept() async {
    if (_handlingAccept) return;
    HapticFeedback.mediumImpact();
    final roomName = _incomingRoomName;
    final callId = _incomingCallId;
    final callerId = _callerId;
    final callerName = _callerName;
    final callerAvatar = _callerAvatar;
    if (roomName == null || callerId.isEmpty) return;

    final navCtx = pageClockNavigatorKey.currentContext;
    if (navCtx == null || !navCtx.mounted) return;

    _handlingAccept = true;
    _stopRingingUi(dismissCallKit: false);
    if (CallService.isAndroid &&
        await CallService.isCallActiveInCallKit(callId ?? '', roomName: roomName)) {
      await CallService.dismissCallKit(
        callId,
        suppressDeclineEvent: true,
        suppressEndEvent: true,
        roomName: roomName,
      );
    }

    try {
      await CallController.instance.startOrJoinCall(
        context: navCtx,
        peerId: callerId,
        peerName: callerName,
        peerAvatarUrl: callerAvatar,
        incomingRoomName: roomName,
        incomingCallId: callId,
        acceptedFromCallKit: false,
      );
    } finally {
      _handlingAccept = false;
    }
  }

  Future<void> _decline() async {
    HapticFeedback.lightImpact();
    final roomName = _incomingRoomName;
    final callerId = _callerId;
    if (roomName == null) return;
    _stopRingingUi();
    await CallService.endCall(
      peerId: callerId,
      roomName: roomName,
      reason: 'declined',
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _acceptPulse.dispose();
    _authSub?.cancel();
    _callkitSub?.cancel();
    _ringTimer?.cancel();
    _autoTimeoutTimer?.cancel();
    _resubscribeTimer?.cancel();
    PushTokenService.setForegroundCallHandler(null);
    final old = _channel;
    _channel = null;
    if (old != null) {
      try {
        Supabase.instance.client.removeChannel(old);
      } catch (_) {}
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeRing = _incomingRoomName != null;
    if (activeRing && !_acceptPulse.isAnimating) {
      _acceptPulse.repeat(reverse: true);
    } else if (!activeRing && _acceptPulse.isAnimating) {
      _acceptPulse.stop();
      _acceptPulse.value = 1.0;
    }
    final ctrl = CallController.instance;
    final width = MediaQuery.sizeOf(context).width;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final isWide = width >= 720;

    return Stack(
      children: [
        widget.child,
        // Modern dark-glass minimized floating call bar (bottom — NEVER covers AppBar!).
        AnimatedBuilder(
          animation: ctrl,
          builder: (context, _) {
            if (!ctrl.hasActiveCall || !ctrl.isMinimized || activeRing) {
              return const SizedBox.shrink();
            }
            return Positioned(
              bottom: (isWide ? 24 : 84) + keyboardInset,
              right: isWide ? 24 : 14,
              left: isWide ? null : 14,
              child: SafeArea(
                top: false,
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: isWide ? 360 : 420,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(28),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                        child: Material(
                          color: CallTheme.dock.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(28),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(28),
                            onTap: () {
                              HapticFeedback.selectionClick();
                              ctrl.restoreCallScreen();
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(28),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.14),
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.4),
                                    blurRadius: 20,
                                    offset: const Offset(0, 8),
                                  ),
                                ],
                              ),
                              child: Row(
                                children: [
                                  Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      CallAvatarCircle(
                                        name: ctrl.peerName,
                                        avatarUrl: ctrl.peerAvatarUrl,
                                        size: 36,
                                      ),
                                      Positioned(
                                        right: -1,
                                        bottom: -1,
                                        child: Container(
                                          width: 11,
                                          height: 11,
                                          decoration: BoxDecoration(
                                            color: ctrl.isConnected
                                                ? CallTheme.emerald
                                                : CallTheme.accent,
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: CallTheme.dock,
                                              width: 2,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          ctrl.peerName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 1),
                                        Row(
                                          children: [
                                            if (ctrl.isConnected &&
                                                ctrl.peerSpeaking) ...[
                                              const VoiceWaveform(
                                                active: true,
                                                height: 10,
                                              ),
                                              const SizedBox(width: 5),
                                            ],
                                            Flexible(
                                              child: Text(
                                                ctrl.statusLabel,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w600,
                                                  color: ctrl.isConnected
                                                      ? CallTheme.emerald
                                                      : CallTheme.accent,
                                                  fontFeatures: const [
                                                    FontFeature.tabularFigures(),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                  // NO Tooltip widget here — IncomingCallListener
                                  // sits above Navigator's Overlay!
                                  Semantics(
                                    button: true,
                                    label: ctrl.muted ? 'Unmute' : 'Mute',
                                    child: Material(
                                      color: ctrl.muted
                                          ? Colors.white
                                          : Colors.white.withValues(alpha: 0.12),
                                      shape: const CircleBorder(),
                                      child: InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: () {
                                          HapticFeedback.lightImpact();
                                          ctrl.toggleMute();
                                        },
                                        child: SizedBox(
                                          width: 34,
                                          height: 34,
                                          child: Icon(
                                            ctrl.muted
                                                ? Icons.mic_off_rounded
                                                : Icons.mic_rounded,
                                            size: 17,
                                            color: ctrl.muted
                                                ? CallTheme.bg
                                                : Colors.white,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Semantics(
                                    button: true,
                                    label: 'End call',
                                    child: Material(
                                      color: CallTheme.danger,
                                      shape: const CircleBorder(),
                                      child: InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: () {
                                          HapticFeedback.mediumImpact();
                                          ctrl.hangUp();
                                        },
                                        child: const SizedBox(
                                          width: 34,
                                          height: 34,
                                          child: Icon(
                                            Icons.call_end_rounded,
                                            size: 17,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        // Alive full-screen incoming call screen (ABOVE all routes!).
        if (activeRing)
          Positioned.fill(
            child: PopScope(
              canPop: false,
              child: Material(
                color: CallTheme.bg,
              child: CallAmbientBackdrop(
                avatarUrl: _callerAvatar,
                tint: CallTheme.accent,
                child: SafeArea(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final isCompact = constraints.maxHeight < 520;
                      return SingleChildScrollView(
                        physics: const ClampingScrollPhysics(),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight,
                          ),
                          child: IntrinsicHeight(
                            child: Column(
                              children: [
                                SizedBox(height: isCompact ? 16 : 32),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: CallTheme.accent
                                        .withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: CallTheme.accent
                                          .withValues(alpha: 0.4),
                                    ),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      VoiceWaveform(
                                        active: true,
                                        color: CallTheme.accent,
                                        height: 12,
                                      ),
                                      SizedBox(width: 7),
                                      Flexible(
                                        child: Text(
                                          'Incoming audio call',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                            color: CallTheme.accent,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const Spacer(),
                                CallAvatarStage(
                                  name: _callerName,
                                  avatarUrl: _callerAvatar,
                                  accentColor: CallTheme.accent,
                                  isRinging: true,
                                  isSpeaking: false,
                                  avatarSize: isCompact ? 92 : 132,
                                ),
                                SizedBox(height: isCompact ? 12 : 20),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                  ),
                                  child: Text(
                                    _callerName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: isCompact ? 22 : 29,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.6,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                const Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 24),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.lock_outline_rounded,
                                        size: 13,
                                        color: CallTheme.mutedText,
                                      ),
                                      SizedBox(width: 5),
                                      Flexible(
                                        child: Text(
                                          'Audio call • Ringing…',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: CallTheme.mutedText,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const Spacer(flex: 2),
                                Padding(
                                  padding: EdgeInsets.only(
                                    bottom: isCompact ? 22 : 48,
                                    left: 36,
                                    right: 36,
                                  ),
                                  child: Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceEvenly,
                                    children: [
                                      Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Semantics(
                                            button: true,
                                            label: 'Decline call',
                                            child: Material(
                                              color: CallTheme.danger,
                                              shape: const CircleBorder(),
                                              child: InkWell(
                                                customBorder:
                                                    const CircleBorder(),
                                                onTap: _decline,
                                                child: const SizedBox(
                                                  width: 72,
                                                  height: 72,
                                                  child: Icon(
                                                    Icons.call_end_rounded,
                                                    color: Colors.white,
                                                    size: 32,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(height: 10),
                                          const Text(
                                            'Decline',
                                            style: TextStyle(
                                              color: Colors.white70,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                      Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          ScaleTransition(
                                            scale: _acceptPulse,
                                            child: Semantics(
                                              button: true,
                                              label: 'Accept call',
                                              child: Container(
                                                decoration: BoxDecoration(
                                                  shape: BoxShape.circle,
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color: CallTheme.emerald
                                                          .withValues(alpha: 0.4),
                                                      blurRadius: 24,
                                                      spreadRadius: 2,
                                                    ),
                                                  ],
                                                ),
                                                child: Material(
                                                  color: const Color(0xFF15803D),
                                                  shape: const CircleBorder(),
                                                  child: InkWell(
                                                    customBorder:
                                                        const CircleBorder(),
                                                    onTap: _accept,
                                                    child: const SizedBox(
                                                      width: 72,
                                                      height: 72,
                                                      child: Icon(
                                                        Icons.call_rounded,
                                                        color: Colors.white,
                                                        size: 32,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(height: 10),
                                          const Text(
                                            'Accept',
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            ),
          ),
      ],
    );
  }
}
