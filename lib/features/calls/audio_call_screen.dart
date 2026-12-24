import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'call_service.dart';

/// Launches an audio-only LiveKit call screen as a caller or callee.
Future<void> openAudioCallScreen(
  BuildContext context, {
  required String peerId,
  required String peerName,
  String? peerAvatarUrl,
  String? incomingCallId,
}) async {
  await Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => AudioCallScreen(
        peerId: peerId,
        peerName: peerName,
        peerAvatarUrl: peerAvatarUrl,
        incomingCallId: incomingCallId,
      ),
    ),
  );
}

class AudioCallScreen extends StatefulWidget {
  const AudioCallScreen({
    super.key,
    required this.peerId,
    required this.peerName,
    this.peerAvatarUrl,
    this.incomingCallId,
  });

  final String peerId;
  final String peerName;
  final String? peerAvatarUrl;
  final String? incomingCallId;

  @override
  State<AudioCallScreen> createState() => _AudioCallScreenState();
}

class _AudioCallScreenState extends State<AudioCallScreen>
    with SingleTickerProviderStateMixin {
  Room? _room;
  EventsListener<RoomEvent>? _roomListener;
  RealtimeChannel? _callChannel;
  Timer? _durationTimer;
  Timer? _ringTimeout;
  late final AnimationController _pulseController;

  CallSession? _call;
  String _statusText = 'Connecting…';
  bool _muted = false;
  bool _speakerOn = true;
  bool _peerJoined = false;
  bool _closing = false;
  int _elapsedSeconds = 0;

  bool get _isIncoming => widget.incomingCallId != null;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    _startOrJoin();
  }

  Future<bool> _ensureMicPermission() async {
    if (kIsWeb) return true;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return true;
    }
    final status = await Permission.microphone.request();
    return status.isGranted;
  }

  Future<void> _startOrJoin() async {
    try {
      final hasMic = await _ensureMicPermission();
      if (!hasMic) {
        _finishWithMessage('Microphone permission is required for audio calls.');
        return;
      }

      if (!mounted) return;
      setState(() => _statusText = _isIncoming ? 'Joining…' : 'Calling…');

      final payload = _isIncoming
          ? await CallService.joinCall(widget.incomingCallId!)
          : await CallService.startAudioCall(widget.peerId);

      if (!mounted || _closing) {
        await CallService.endCall(payload.call.id);
        return;
      }

      _call = payload.call;
      _subscribeToCallRow(payload.call.id);

      if (!_isIncoming) {
        setState(() => _statusText = 'Ringing…');
        _ringTimeout = Timer(const Duration(seconds: 35), () {
          if (!_peerJoined && !_closing && mounted) {
            _hangUp(reason: 'missed', status: 'No answer');
          }
        });
      }

      final room = Room(
        roomOptions: const RoomOptions(
          defaultAudioCaptureOptions: AudioCaptureOptions(
            echoCancellation: true,
            noiseSuppression: true,
            autoGainControl: true,
          ),
        ),
      );

      final listener = room.createListener();
      listener
        ..on<ParticipantConnectedEvent>((_) => _handlePeerJoined())
        ..on<ParticipantDisconnectedEvent>((_) {
          if (!_closing && mounted) {
            _hangUp(reason: 'ended', status: 'Call ended');
          }
        })
        ..on<RoomReconnectingEvent>((_) {
          if (mounted && !_closing) {
            setState(() => _statusText = 'Reconnecting…');
          }
        })
        ..on<RoomReconnectedEvent>((_) {
          if (mounted && !_closing) {
            setState(() => _statusText = _peerJoined ? 'Connected' : 'Ringing…');
          }
        })
        ..on<RoomDisconnectedEvent>((_) {
          if (!_closing && mounted) {
            _closeScreen();
          }
        });

      await room.connect(payload.url, payload.token);
      await room.localParticipant?.setMicrophoneEnabled(true);

      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        await room.setSpeakerOn(_speakerOn);
      }

      if (!mounted || _closing) {
        await room.disconnect();
        await room.dispose();
        return;
      }

      _room = room;
      _roomListener = listener;

      if (room.remoteParticipants.isNotEmpty) {
        _handlePeerJoined();
      }
    } on CallServiceException catch (e) {
      _finishWithMessage(e.message);
    } catch (_) {
      _finishWithMessage('Audio call could not connect.');
    }
  }

  void _subscribeToCallRow(String callId) {
    _callChannel?.unsubscribe();
    _callChannel = Supabase.instance.client
        .channel('call-state-$callId')
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'calls',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'id',
            value: callId,
          ),
          callback: (payload) {
            final status = payload.newRecord['status'] as String?;
            if (!mounted || _closing || status == null) return;
            if (status == 'declined') {
              _finishWithMessage('Call declined');
            } else if (status == 'cancelled' || status == 'missed' || status == 'ended') {
              _finishWithMessage('Call ended');
            } else if (status == 'active' && _peerJoined == false) {
              setState(() => _statusText = 'Connecting audio…');
            }
          },
        )
        .subscribe();
  }

  void _handlePeerJoined() {
    if (_peerJoined || _closing || !mounted) return;
    _ringTimeout?.cancel();
    setState(() {
      _peerJoined = true;
      _statusText = 'Connected';
    });
    _durationTimer?.cancel();
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsedSeconds++);
    });
  }

  Future<void> _toggleMute() async {
    final next = !_muted;
    try {
      await _room?.localParticipant?.setMicrophoneEnabled(!next);
      if (mounted) setState(() => _muted = next);
    } catch (_) {}
  }

  Future<void> _toggleSpeaker() async {
    if (kIsWeb) return;
    final next = !_speakerOn;
    try {
      await _room?.setSpeakerOn(next);
      if (mounted) setState(() => _speakerOn = next);
    } catch (_) {}
  }

  Future<void> _hangUp({String? reason, String status = 'Call ended'}) async {
    if (_closing) return;
    _closing = true;
    _ringTimeout?.cancel();
    _durationTimer?.cancel();
    if (mounted) setState(() => _statusText = status);

    final call = _call;
    if (call != null) {
      await CallService.endCall(call.id, reason: reason);
    }
    await _disposeRoom();
    _closeScreen();
  }

  void _finishWithMessage(String message) {
    if (_closing) return;
    _closing = true;
    _ringTimeout?.cancel();
    _durationTimer?.cancel();
    _disposeRoom();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(message),
      ),
    );
    _closeScreen();
  }

  void _closeScreen() {
    if (!mounted) return;
    final nav = Navigator.of(context, rootNavigator: true);
    if (nav.canPop()) nav.pop();
  }

  Future<void> _disposeRoom() async {
    _callChannel?.unsubscribe();
    _callChannel = null;
    await _roomListener?.dispose();
    _roomListener = null;
    final room = _room;
    _room = null;
    if (room != null) {
      try {
        await room.disconnect();
      } catch (_) {}
      try {
        await room.dispose();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _closing = true;
    _ringTimeout?.cancel();
    _durationTimer?.cancel();
    _pulseController.dispose();
    _disposeRoom();
    super.dispose();
  }

  String _formatDuration(int total) {
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    const bg = Color(0xFF11161F);
    const surface = Color(0xFF18202D);
    const accent = Color(0xFFFF7A18);
    const emerald = Color(0xFF22C55E);

    final hasAvatar =
        widget.peerAvatarUrl != null && widget.peerAvatarUrl!.startsWith('https://');
    final subtitle = _peerJoined ? _formatDuration(_elapsedSeconds) : _statusText;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _hangUp();
      },
      child: Scaffold(
        backgroundColor: bg,
        body: SafeArea(
          child: Column(
            children: [
              // Top bar
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: (_peerJoined ? emerald : accent).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: (_peerJoined ? emerald : accent).withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.graphic_eq_rounded,
                            size: 14,
                            color: _peerJoined ? emerald : accent,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _peerJoined ? 'Audio live' : 'Audio call',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: _peerJoined ? emerald : accent,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                  ],
                ),
              ),

              const Spacer(),

              // Pulsing avatar
              AnimatedBuilder(
                animation: _pulseController,
                builder: (context, child) {
                  final t = _pulseController.value;
                  return Stack(
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: 148 + (t * 48),
                        height: 148 + (t * 48),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: (_peerJoined ? emerald : accent)
                              .withValues(alpha: (1 - t) * 0.22),
                        ),
                      ),
                      Container(
                        width: 136,
                        height: 136,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: (_peerJoined ? emerald : accent).withValues(alpha: 0.45),
                            width: 3,
                          ),
                        ),
                      ),
                      child!,
                    ],
                  );
                },
                child: ClipOval(
                  child: Container(
                    width: 124,
                    height: 124,
                    color: const Color(0xFF253042),
                    alignment: Alignment.center,
                    child: hasAvatar
                        ? Image.network(
                            widget.peerAvatarUrl!,
                            width: 124,
                            height: 124,
                            fit: BoxFit.cover,
                            webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                            errorBuilder: (_, __, ___) => Text(
                              _initials(widget.peerName),
                              style: const TextStyle(
                                fontSize: 40,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                          )
                        : Text(
                            _initials(widget.peerName),
                            style: const TextStyle(
                              fontSize: 40,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                  ),
                ),
              ),

              const SizedBox(height: 28),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  widget.peerName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    letterSpacing: -0.4,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _peerJoined ? emerald : const Color(0xFF9AA5B8),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),

              const Spacer(flex: 2),

              // Controls bar
              Padding(
                padding: const EdgeInsets.only(bottom: 32, left: 24, right: 24),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                  decoration: BoxDecoration(
                    color: surface,
                    borderRadius: BorderRadius.circular(40),
                    border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _CallControlButton(
                        icon: _muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                        label: _muted ? 'Unmute' : 'Mute',
                        active: _muted,
                        onTap: _toggleMute,
                      ),
                      if (!kIsWeb) ...[
                        const SizedBox(width: 20),
                        _CallControlButton(
                          icon: _speakerOn
                              ? Icons.volume_up_rounded
                              : Icons.hearing_rounded,
                          label: 'Speaker',
                          active: _speakerOn,
                          onTap: _toggleSpeaker,
                        ),
                      ],
                      const SizedBox(width: 24),
                      Tooltip(
                        message: 'End call',
                        child: Material(
                          color: const Color(0xFFEF4444),
                          shape: const CircleBorder(),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () => _hangUp(),
                            child: const SizedBox(
                              width: 58,
                              height: 58,
                              child: Icon(
                                Icons.call_end_rounded,
                                color: Colors.white,
                                size: 28,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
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

class _CallControlButton extends StatelessWidget {
  const _CallControlButton({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Material(
        color: active ? Colors.white : Colors.white.withValues(alpha: 0.09),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 54,
            height: 54,
            child: Icon(
              icon,
              color: active ? const Color(0xFF11161F) : Colors.white,
              size: 24,
            ),
          ),
        ),
      ),
    );
  }
}
