import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/completion_sound_service.dart';
import '../../core/services/notification_service.dart';
import 'audio_call_screen.dart';
import 'call_service.dart';

/// Listens for ephemeral incoming audio call broadcasts (ZERO DB storage!) and
/// pops a **full-screen** Instagram-style Accept / Decline screen.
class IncomingCallListener extends StatefulWidget {
  const IncomingCallListener({super.key, required this.child});
  final Widget child;

  @override
  State<IncomingCallListener> createState() => _IncomingCallListenerState();
}

class _IncomingCallListenerState extends State<IncomingCallListener>
    with WidgetsBindingObserver {
  RealtimeChannel? _channel;
  String? _userId;
  String? _activeRoomName;
  String _callerId = '';
  String _callerName = 'Friend';
  String? _callerAvatar;
  bool _appResumed = true;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appResumed =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed ||
            WidgetsBinding.instance.lifecycleState == null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  void _sync() {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == _userId) return;
    _channel?.unsubscribe();
    _channel = null;
    _userId = uid;
    if (uid == null) return;

    _channel = Supabase.instance.client
        .channel(CallService.signalChannelName(uid))
        .onBroadcast(
          event: 'ring',
          callback: (payload) => _onRing(payload),
        )
        .onBroadcast(
          event: 'end',
          callback: (payload) => _onEnd(payload),
        )
        .subscribe();
  }

  Future<void> _onRing(Map<String, dynamic> payload) async {
    final roomName = payload['roomName'] as String?;
    final callerId = payload['callerId'] as String?;
    if (roomName == null || callerId == null || callerId == _userId) return;
    if (_activeRoomName != null) return;

    var name = (payload['callerName'] as String?)?.trim() ?? '';
    var avatar = (payload['callerAvatar'] as String?)?.trim();
    if (name.isEmpty) name = 'Friend';
    if (avatar != null && avatar.isEmpty) avatar = null;

    if (!mounted) return;
    setState(() {
      _activeRoomName = roomName;
      _callerId = callerId;
      _callerName = name;
      _callerAvatar = avatar;
    });

    if (_isAndroid && !_appResumed) {
      await NotificationService.showIncomingCallAlert(callerName: name);
    } else {
      CompletionSoundService.playCalmChime();
    }
  }

  void _onEnd(Map<String, dynamic> payload) {
    final roomName = payload['roomName'] as String?;
    if (_activeRoomName == null) return;
    if (roomName != null && roomName != _activeRoomName) return;
    NotificationService.cancelIncomingCallAlert();
    if (mounted) {
      setState(() => _activeRoomName = null);
    }
  }

  Future<void> _accept() async {
    final roomName = _activeRoomName;
    final callerId = _callerId;
    final callerName = _callerName;
    final callerAvatar = _callerAvatar;
    if (roomName == null || callerId.isEmpty) return;

    NotificationService.cancelIncomingCallAlert();
    setState(() => _activeRoomName = null);

    await openAudioCallScreen(
      context,
      peerId: callerId,
      peerName: callerName,
      peerAvatarUrl: callerAvatar,
      incomingRoomName: roomName,
    );
  }

  Future<void> _decline() async {
    final roomName = _activeRoomName;
    final callerId = _callerId;
    if (roomName == null) return;

    NotificationService.cancelIncomingCallAlert();
    setState(() => _activeRoomName = null);

    await CallService.endCall(
      peerId: callerId,
      roomName: roomName,
      reason: 'declined',
    );
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _channel?.unsubscribe();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeRoomName != null;
    final hasAvatar =
        _callerAvatar != null && _callerAvatar!.startsWith('https://');

    return Stack(
      children: [
        widget.child,
        if (active)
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
                      'PageClock Audio • Not recorded or stored',
                      style: TextStyle(
                        color: Color(0xFF8B98AC),
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const Spacer(flex: 2),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 48, left: 40, right: 40),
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
