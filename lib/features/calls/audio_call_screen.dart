import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'call_service.dart';

const _noiseCancellationPrefKey = 'call_noise_suppression_enabled';

/// Launches a full-screen ephemeral audio-only LiveKit call screen.
/// Calls are NEVER stored in the database.
Future<void> openAudioCallScreen(
  BuildContext context, {
  required String peerId,
  required String peerName,
  String? peerAvatarUrl,
  String? incomingRoomName,
}) async {
  await Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => AudioCallScreen(
        peerId: peerId,
        peerName: peerName,
        peerAvatarUrl: peerAvatarUrl,
        incomingRoomName: incomingRoomName,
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
    this.incomingRoomName,
  });

  final String peerId;
  final String peerName;
  final String? peerAvatarUrl;
  final String? incomingRoomName;

  @override
  State<AudioCallScreen> createState() => _AudioCallScreenState();
}

class _AudioCallScreenState extends State<AudioCallScreen>
    with SingleTickerProviderStateMixin {
  Room? _room;
  EventsListener<RoomEvent>? _roomListener;
  RealtimeChannel? _signalChannel;
  Timer? _durationTimer;
  Timer? _ringTimeout;
  late final AnimationController _pulseController;

  String? _roomName;
  String _statusText = 'Connecting…';
  bool _muted = false;
  bool _speakerOn = true;
  bool _noiseCancellation = true;
  bool _togglingNoise = false;
  bool _peerJoined = false;
  bool _closing = false;
  int _elapsedSeconds = 0;

  ConnectionQuality _localQuality = ConnectionQuality.unknown;
  ConnectionQuality _peerQuality = ConnectionQuality.unknown;

  bool get _isIncoming => widget.incomingRoomName != null;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    _initPrefsAndCall();
  }

  Future<void> _initPrefsAndCall() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_noiseCancellationPrefKey);
      if (saved != null && mounted) {
        setState(() => _noiseCancellation = saved);
      }
    } catch (_) {}
    await _startOrJoin();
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

  AudioCaptureOptions _captureOptions(bool noiseCancel) {
    return AudioCaptureOptions(
      echoCancellation: true,
      noiseSuppression: noiseCancel,
      // When Noise Cancellation is OFF, also turn off aggressive AGC so quiet
      // words are never gated or clipped.
      autoGainControl: noiseCancel,
      highPassFilter: noiseCancel,
    );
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

      final me = Supabase.instance.client.auth.currentUser;
      final myUid = me?.id;
      String myName = me?.email?.split('@').first ?? 'PageClock user';
      String? myAvatar;
      if (myUid != null && !_isIncoming) {
        try {
          final row = await Supabase.instance.client
              .from('friend_profiles')
              .select('display_name, avatar_url')
              .eq('user_id', myUid)
              .maybeSingle();
          final fetched = (row?['display_name'] as String?)?.trim();
          if (fetched != null && fetched.isNotEmpty) myName = fetched;
          myAvatar = row?['avatar_url'] as String?;
        } catch (_) {}
      }

      final payload = _isIncoming
          ? await CallService.joinCall(
              roomName: widget.incomingRoomName!,
              peerId: widget.peerId,
            )
          : await CallService.startAudioCall(
              calleeId: widget.peerId,
              callerName: myName,
              callerAvatarUrl: myAvatar,
            );

      if (!mounted || _closing) {
        await CallService.endCall(peerId: widget.peerId, roomName: payload.roomName);
        return;
      }

      _roomName = payload.roomName;
      if (myUid != null) {
        _subscribeToEphemeralSignals(myUid, payload.roomName);
      }

      if (!_isIncoming) {
        setState(() => _statusText = 'Ringing…');
        _ringTimeout = Timer(const Duration(seconds: 35), () {
          if (!_peerJoined && !_closing && mounted) {
            _hangUp(reason: 'missed', status: 'No answer');
          }
        });
      }

      final room = Room(
        roomOptions: RoomOptions(
          adaptiveStream: true,
          dynacast: true,
          defaultAudioCaptureOptions: _captureOptions(_noiseCancellation),
          // Disable DTX so Opus never clips the start/end of quiet words or breaks voices.
          defaultAudioPublishOptions: const AudioPublishOptions(
            dtx: false,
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
        ..on<ParticipantConnectionQualityUpdatedEvent>((e) {
          if (!mounted || _closing) return;
          setState(() {
            if (e.participant is LocalParticipant) {
              _localQuality = e.connectionQuality;
            } else {
              _peerQuality = e.connectionQuality;
            }
          });
        })
        ..on<RoomReconnectingEvent>((_) {
          if (mounted && !_closing) {
            setState(() {
              _localQuality = ConnectionQuality.lost;
              _statusText = 'Reconnecting…';
            });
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
      await room.localParticipant?.setMicrophoneEnabled(
        true,
        audioCaptureOptions: _captureOptions(_noiseCancellation),
      );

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

  void _subscribeToEphemeralSignals(String myUid, String roomName) {
    _signalChannel?.unsubscribe();
    _signalChannel = Supabase.instance.client
        .channel('${CallService.signalChannelName(myUid)}-active')
        .onBroadcast(
          event: 'end',
          callback: (payload) {
            if (!mounted || _closing) return;
            final r = payload['roomName'] as String?;
            if (r != null && r != roomName) return;
            final reason = payload['reason'] as String?;
            _finishWithMessage(reason == 'declined' ? 'Call declined' : 'Call ended');
          },
        )
        .onBroadcast(
          event: 'accept',
          callback: (payload) {
            if (!mounted || _closing) return;
            final r = payload['roomName'] as String?;
            if (r != null && r != roomName) return;
            if (!_peerJoined) {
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

  Future<void> _toggleNoiseCancellation() async {
    if (_togglingNoise) return;
    final next = !_noiseCancellation;
    setState(() {
      _noiseCancellation = next;
      _togglingNoise = true;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_noiseCancellationPrefKey, next);

      final local = _room?.localParticipant;
      if (local != null && !_muted) {
        // Re-apply audio capture options live without disconnecting the call.
        await local.setMicrophoneEnabled(false);
        await local.setMicrophoneEnabled(
          true,
          audioCaptureOptions: _captureOptions(next),
        );
      }
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
            content: Text(
              next
                  ? 'Noise cancellation ON'
                  : 'Noise cancellation OFF — full raw voice',
            ),
          ),
        );
      }
    } catch (_) {} finally {
      if (mounted) setState(() => _togglingNoise = false);
    }
  }

  ConnectionQuality get _effectiveQuality {
    // Show the worse of local/peer quality when both are known so issues surface early.
    int rank(ConnectionQuality q) {
      switch (q) {
        case ConnectionQuality.excellent:
          return 4;
        case ConnectionQuality.good:
          return 3;
        case ConnectionQuality.poor:
          return 2;
        case ConnectionQuality.lost:
          return 1;
        case ConnectionQuality.unknown:
          return 0;
      }
    }

    final lr = rank(_localQuality);
    final pr = rank(_peerQuality);
    if (lr == 0 && pr == 0) return ConnectionQuality.unknown;
    if (lr == 0) return _peerQuality;
    if (pr == 0) return _localQuality;
    return lr <= pr ? _localQuality : _peerQuality;
  }

  Future<void> _hangUp({String reason = 'ended', String status = 'Call ended'}) async {
    if (_closing) return;
    _closing = true;
    _ringTimeout?.cancel();
    _durationTimer?.cancel();
    if (mounted) setState(() => _statusText = status);

    final roomName = _roomName;
    if (roomName != null) {
      await CallService.endCall(
        peerId: widget.peerId,
        roomName: roomName,
        reason: reason,
      );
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
    _signalChannel?.unsubscribe();
    _signalChannel = null;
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
              // Top bar: live status + Wi-Fi/Network strength indicator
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
                            _peerJoined ? 'HD Audio • No DB' : 'Audio call',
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
                    _SignalStrengthBadge(quality: _effectiveQuality),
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
              const SizedBox(height: 12),
              Text(
                _noiseCancellation
                    ? 'Noise cancellation ON • Continuous speech'
                    : 'Noise cancellation OFF • Raw full voice',
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFF7D8A9E),
                ),
              ),

              const Spacer(flex: 2),

              // Controls bar
              Padding(
                padding: const EdgeInsets.only(bottom: 32, left: 16, right: 16),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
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
                      const SizedBox(width: 14),
                      _CallControlButton(
                        icon: _noiseCancellation
                            ? Icons.noise_control_off_rounded
                            : Icons.noise_aware_rounded,
                        label: _noiseCancellation
                            ? 'Noise cancellation ON'
                            : 'Noise cancellation OFF',
                        active: _noiseCancellation,
                        activeColor: const Color(0xFF22C55E),
                        onTap: _toggleNoiseCancellation,
                      ),
                      if (!kIsWeb) ...[
                        const SizedBox(width: 14),
                        _CallControlButton(
                          icon: _speakerOn
                              ? Icons.volume_up_rounded
                              : Icons.hearing_rounded,
                          label: 'Speaker',
                          active: _speakerOn,
                          onTap: _toggleSpeaker,
                        ),
                      ],
                      const SizedBox(width: 18),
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

class _SignalStrengthBadge extends StatelessWidget {
  const _SignalStrengthBadge({required this.quality});
  final ConnectionQuality quality;

  @override
  Widget build(BuildContext context) {
    final (int bars, Color color, String label) = switch (quality) {
      ConnectionQuality.excellent => (4, const Color(0xFF22C55E), 'Strong'),
      ConnectionQuality.good => (3, const Color(0xFF4ADE80), 'Good'),
      ConnectionQuality.poor => (2, const Color(0xFFF59E0B), 'Weak'),
      ConnectionQuality.lost => (1, const Color(0xFFEF4444), 'Poor'),
      ConnectionQuality.unknown => (2, const Color(0xFF7D8A9E), 'Checking'),
    };

    return Tooltip(
      message: 'Network quality: $label',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 14,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: List.generate(4, (i) {
                  final active = i < bars;
                  return Container(
                    width: 3,
                    height: 5.0 + (i * 3.0),
                    margin: EdgeInsets.only(right: i < 3 ? 2 : 0),
                    decoration: BoxDecoration(
                      color: active ? color : Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  );
                }),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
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
    this.activeColor,
  });

  final IconData icon;
  final String label;
  final bool active;
  final Color? activeColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? (activeColor ?? Colors.white)
        : Colors.white.withValues(alpha: 0.09);
    final fg = active
        ? (activeColor != null ? Colors.white : const Color(0xFF11161F))
        : Colors.white;
    return Tooltip(
      message: label,
      child: Material(
        color: bg,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 52,
            height: 52,
            child: Icon(icon, color: fg, size: 23),
          ),
        ),
      ),
    );
  }
}
