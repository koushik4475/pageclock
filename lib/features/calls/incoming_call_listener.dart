import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/call_event.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/completion_sound_service.dart';
import '../../core/services/push_token_service.dart';
import 'audio_call_screen.dart';
import 'call_service.dart';

/// Root-level incoming call coordinator mounted inside `MaterialApp.builder`.
///
/// Sits ABOVE all pushed routes (`FriendsScreen`, `FriendChatScreen`, Profile,
/// Inbox, sidebars & nav bars) so incoming calls are ALWAYS visible regardless
/// of where the user is in the app. Also bridges native Android CallKit events
/// (including cold-start Accept from a killed app) and renders the minimized
/// floating active-call bar when the user minimizes `AudioCallScreen`.
class IncomingCallListener extends StatefulWidget {
  const IncomingCallListener({super.key, required this.child});
  final Widget child;

  @override
  State<IncomingCallListener> createState() => _IncomingCallListenerState();
}

class _IncomingCallListenerState extends State<IncomingCallListener>
    with WidgetsBindingObserver {
  RealtimeChannel? _channel;
  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<CallEvent?>? _callkitSub;
  Timer? _ringTimer;
  Timer? _autoTimeoutTimer;

  String? _userId;
  String? _incomingCallId;
  String? _incomingRoomName;
  String _callerId = '';
  String _callerName = 'Friend';
  String? _callerAvatar;
  bool _appResumed = true;
  bool _handlingAccept = false;
  final Set<String> _handledCallIds = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appResumed =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed ||
            WidgetsBinding.instance.lifecycleState == null;

    PushTokenService.setForegroundCallHandler(_onFcmCallData);
    _listenAuthChanges();
    _listenCallKitEvents();
    _syncChannel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkColdStartAcceptedCall();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (_appResumed) {
      _syncChannel(forceResubscribe: false);
      _checkColdStartAcceptedCall();
    }
  }

  void _listenAuthChanges() {
    try {
      _authSub =
          Supabase.instance.client.auth.onAuthStateChange.listen((state) {
        final nextUid = state.session?.user.id;
        if (nextUid != _userId) {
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
        case CallEventActionCallAccept(:final callKitParams):
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          _acceptFromCallKit(extra, callKitParams.id);
        case CallEventActionCallDecline(:final callKitParams):
          final extra = callKitParams.extra ?? const <String, dynamic>{};
          final roomName = (extra['roomName'] as String?) ?? '';
          final callerId = (extra['callerId'] as String?) ?? '';
          _stopRingingUi();
          if (roomName.isNotEmpty && callerId.isNotEmpty) {
            CallService.endCall(
              peerId: callerId,
              roomName: roomName,
              reason: 'declined',
            );
          }
          CallService.dismissCallKit(callKitParams.id);
        case CallEventActionCallEnded(:final callKitParams):
          if (_incomingCallId == callKitParams.id) {
            _stopRingingUi();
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

  Future<void> _checkColdStartAcceptedCall() async {
    if (!CallService.isAndroid || _handlingAccept) return;
    if (CallService.activeCall.value != null) return;
    try {
      final calls = await FlutterCallkitIncoming.activeCalls();
      for (final call in calls) {
        if (!call.isAccepted) continue;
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
        await _acceptFromCallKit(extra, call.id);
        break;
      }
    } catch (_) {}
  }

  Future<void> _acceptFromCallKit(
    Map<String, dynamic> extra,
    String callId,
  ) async {
    if (_handlingAccept) return;
    final roomName = (extra['roomName'] as String?) ?? '';
    final callerId = (extra['callerId'] as String?) ?? '';
    final callerName = (extra['callerName'] as String?) ?? 'Friend';
    final callerAvatar = (extra['callerAvatar'] as String?)?.trim();
    if (roomName.isEmpty || callerId.isEmpty) return;

    _handlingAccept = true;
    _stopRingingUi();
    await CallService.dismissCallKit(callId);

    final navCtx = pageClockNavigatorKey.currentContext;
    if (navCtx == null || !navCtx.mounted) {
      _handlingAccept = false;
      return;
    }

    try {
      await openAudioCallScreen(
        navCtx,
        peerId: callerId,
        peerName: callerName,
        peerAvatarUrl:
            (callerAvatar != null && callerAvatar.isNotEmpty) ? callerAvatar : null,
        incomingRoomName: roomName,
        incomingCallId: callId,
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
    } else if (type == 'call_ended' ||
        type == 'cancel_call' ||
        type == 'answered_elsewhere') {
      _handleEndSignal({
        'callId': data['call_id'],
        'roomName': data['room_name'],
      });
    }
  }

  void _syncChannel({bool forceResubscribe = false}) {
    final SupabaseClient client;
    try {
      client = Supabase.instance.client;
    } catch (_) {
      return;
    }
    final uid = client.auth.currentUser?.id;
    if (!forceResubscribe && uid == _userId && _channel != null) return;

    final old = _channel;
    _channel = null;
    if (old != null) {
      client.removeChannel(old);
    }
    _userId = uid;
    if (uid == null) {
      _stopRingingUi();
      return;
    }

    _channel = client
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
          event: 'end',
          callback: (raw) =>
              _handleEndSignal(CallService.unwrapBroadcastPayload(raw)),
        )
        .onBroadcast(
          event: 'answered_elsewhere',
          callback: (raw) =>
              _handleEndSignal(CallService.unwrapBroadcastPayload(raw)),
        )
        .subscribe();
  }

  Future<void> _handleIncomingRing(Map<String, dynamic> payload) async {
    final callId = (payload['callId'] as String?) ?? '';
    final roomName = (payload['roomName'] as String?) ?? '';
    final callerId = (payload['callerId'] as String?) ?? '';
    if (roomName.isEmpty || callerId.isEmpty || callerId == _userId) return;

    final expiresAt = (payload['expiresAt'] as num?)?.toInt() ??
        (DateTime.now().millisecondsSinceEpoch + 35000);
    if (DateTime.now().millisecondsSinceEpoch > expiresAt) return;

    final dedupeKey = callId.isNotEmpty ? callId : roomName;
    if (!_handledCallIds.add(dedupeKey)) return;
    if (_handledCallIds.length > 200) {
      _handledCallIds.remove(_handledCallIds.first);
    }

    // Glare check: if we are simultaneously calling this exact friend, lower
    // userId wins cleanly so we don't get two stuck ringing screens.
    final active = CallService.activeCall.value;
    if (active != null) {
      if (active.peerId == callerId &&
          _userId != null &&
          callerId.compareTo(_userId!) < 0 &&
          !active.isIncoming) {
        // Let caller's invite win; our AudioCallScreen handles switching smoothly.
        return;
      }
      // Otherwise we are busy on another call — tell caller immediately.
      await CallService.sendBusy(peerId: callerId, roomName: roomName);
      return;
    }
    if (_incomingRoomName != null) {
      await CallService.sendBusy(peerId: callerId, roomName: roomName);
      return;
    }

    var name = (payload['callerName'] as String?)?.trim() ?? '';
    var avatar = (payload['callerAvatar'] as String?)?.trim();
    if (name.isEmpty) name = 'Friend';
    if (avatar != null && avatar.isEmpty) avatar = null;

    // Acknowledge ringing so caller knows our phone actually received the invite.
    CallService.sendRingingAck(peerId: callerId, roomName: roomName);

    // Background / locked Android: let CallKit show full-screen native CallStyle UI.
    if (CallService.isAndroid && !_appResumed) {
      await CallService.showCallKitIncoming(
        callId: callId.isNotEmpty ? callId : roomName,
        roomName: roomName,
        callerId: callerId,
        callerName: name,
        callerAvatar: avatar,
        expiresAtMs: expiresAt,
      );
      return;
    }

    if (!mounted) return;
    setState(() {
      _incomingCallId = callId.isNotEmpty ? callId : roomName;
      _incomingRoomName = roomName;
      _callerId = callerId;
      _callerName = name;
      _callerAvatar = avatar;
    });

    // Repeat calm ring chime every 3.5s until answered, declined, or timed out.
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

  void _handleEndSignal(Map<String, dynamic> payload) {
    final roomName = payload['roomName'] as String?;
    final callId = payload['callId'] as String?;
    if (callId != null && callId.isNotEmpty) {
      CallService.dismissCallKit(callId);
    }
    if (_incomingRoomName == null) return;
    if (roomName != null &&
        roomName.isNotEmpty &&
        roomName != _incomingRoomName) {
      return;
    }
    _stopRingingUi();
  }

  void _stopRingingUi() {
    _ringTimer?.cancel();
    _ringTimer = null;
    _autoTimeoutTimer?.cancel();
    _autoTimeoutTimer = null;
    final oldId = _incomingCallId;
    if (oldId != null) {
      CallService.dismissCallKit(oldId);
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
    final roomName = _incomingRoomName;
    final callId = _incomingCallId;
    final callerId = _callerId;
    final callerName = _callerName;
    final callerAvatar = _callerAvatar;
    if (roomName == null || callerId.isEmpty) return;

    _handlingAccept = true;
    _stopRingingUi();

    final navCtx = pageClockNavigatorKey.currentContext;
    if (navCtx == null || !navCtx.mounted) {
      _handlingAccept = false;
      return;
    }

    try {
      await openAudioCallScreen(
        navCtx,
        peerId: callerId,
        peerName: callerName,
        peerAvatarUrl: callerAvatar,
        incomingRoomName: roomName,
        incomingCallId: callId,
      );
    } finally {
      _handlingAccept = false;
    }
  }

  Future<void> _decline() async {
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

  String _initials(String name) {
    final parts =
        name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authSub?.cancel();
    _callkitSub?.cancel();
    _ringTimer?.cancel();
    _autoTimeoutTimer?.cancel();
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
    final hasAvatar =
        _callerAvatar != null && _callerAvatar!.startsWith('https://');

    return Stack(
      children: [
        widget.child,
        // Floating active-call mini-bar when user minimizes AudioCallScreen.
        ValueListenableBuilder<ActiveCallSnapshot?>(
          valueListenable: CallService.activeCall,
          builder: (context, call, _) {
            return ValueListenableBuilder<bool>(
              valueListenable: CallService.isCallMinimized,
              builder: (context, minimized, _) {
                if (call == null || !minimized || activeRing) {
                  return const SizedBox.shrink();
                }
                return Positioned(
                  top: 8,
                  left: 12,
                  right: 12,
                  child: SafeArea(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: Material(
                          color: const Color(0xFF15803D),
                          elevation: 8,
                          borderRadius: BorderRadius.circular(28),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(28),
                            onTap: CallService.restoreMinimizedCall,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.graphic_eq_rounded,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      'On call with ${call.peerName} • Tap to return',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'End call',
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(
                                      Icons.call_end_rounded,
                                      color: Colors.white,
                                      size: 20,
                                    ),
                                    onPressed: CallService.hangUpMinimizedCall,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            );
          },
        ),
        // Full-screen foreground incoming call screen (ABOVE all routes!).
        if (activeRing)
          Positioned.fill(
            child: Material(
              color: const Color(0xFF0D121A),
              child: SafeArea(
                child: Column(
                  children: [
                    const SizedBox(height: 28),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFF7A18).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: const Color(0xFFFF7A18).withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.graphic_eq_rounded,
                            size: 16,
                            color: Color(0xFFFF7A18),
                          ),
                          SizedBox(width: 6),
                          Text(
                            'Incoming audio call',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFFF7A18),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: const Color(0xFF22C55E).withValues(alpha: 0.5),
                          width: 3,
                        ),
                      ),
                      child: ClipOval(
                        child: Container(
                          width: 132,
                          height: 132,
                          color: const Color(0xFF253042),
                          alignment: Alignment.center,
                          child: hasAvatar
                              ? Image.network(
                                  _callerAvatar!,
                                  width: 132,
                                  height: 132,
                                  fit: BoxFit.cover,
                                  webHtmlElementStrategy:
                                      WebHtmlElementStrategy.prefer,
                                  errorBuilder: (_, __, ___) => Text(
                                    _initials(_callerName),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 42,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                )
                              : Text(
                                  _initials(_callerName),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 42,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        _callerName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'PageClock Audio • Private & ephemeral',
                      style: TextStyle(
                        color: Color(0xFF8B98AC),
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const Spacer(flex: 2),
                    Padding(
                      padding: const EdgeInsets.only(
                        bottom: 48,
                        left: 40,
                        right: 40,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Material(
                                color: const Color(0xFFEF4444),
                                shape: const CircleBorder(),
                                child: InkWell(
                                  customBorder: const CircleBorder(),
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
                              Material(
                                color: const Color(0xFF22C55E),
                                shape: const CircleBorder(),
                                child: InkWell(
                                  customBorder: const CircleBorder(),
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
                              const SizedBox(height: 10),
                              const Text(
                                'Accept',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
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
          ),
      ],
    );
  }
}
