import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/services/completion_sound_service.dart';
import 'call_service.dart';

const _noiseCancellationPrefKey = 'call_noise_suppression_enabled';
const _fsiPromptedPrefKey = 'call_fsi_prompted_once';

/// Launches a full-screen ephemeral audio-only LiveKit call screen.
/// Calls are NEVER stored in the database.
Future<void> openAudioCallScreen(
  BuildContext context, {
  required String peerId,
  required String peerName,
  String? peerAvatarUrl,
  String? incomingRoomName,
  String? incomingCallId,
}) async {
  // Prevent stacking duplicate call screens from rapid double-taps.
  if (CallService.activeCall.value != null) {
    if (CallService.isCallMinimized.value) {
      CallService.restoreMinimizedCall();
    }
    return;
  }

  final nav = pageClockNavigatorKey.currentState ??
      Navigator.of(context, rootNavigator: true);

  await nav.push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => AudioCallScreen(
        peerId: peerId,
        peerName: peerName,
        peerAvatarUrl: peerAvatarUrl,
        incomingRoomName: incomingRoomName,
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
    this.incomingRoomName,
    this.incomingCallId,
  });

  final String peerId;
  final String peerName;
  final String? peerAvatarUrl;
  final String? incomingRoomName;
  final String? incomingCallId;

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
  Timer? _ringbackTimer;
  late final AnimationController _pulseController;

  String? _roomName;
  String? _callId;
  String _statusText = 'Connecting…';
  bool _muted = false;
  bool _peerMuted = false;
  bool _speakerOn = false; // Default earpiece on phones; Web hides speaker toggle.
  bool _noiseCancellation = true;
  bool _togglingNoise = false;
  bool _peerJoined = false;
  bool _closing = false;
  bool _minimized = false;
  bool _needsAudioUnlock = false;
  bool _showFsiTip = false;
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
    CallService.isCallScreenVisible.value = true;
    CallService.isCallMinimized.value = false;
    CallService.registerActiveCallCallbacks(
      onRestore: _restoreFromMiniBar,
      onHangUp: () => _hangUp(),
    );
    _initPrefsAndCall();
  }

  Future<void> _initPrefsAndCall() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_noiseCancellationPrefKey);
      if (saved != null && mounted) {
        setState(() => _noiseCancellation = saved);
      }
      if (CallService.isAndroid &&
          !(prefs.getBool(_fsiPromptedPrefKey) ?? false)) {
        final canFsi = await CallService.canUseFullScreenIntent();
        if (!canFsi && mounted) {
          setState(() => _showFsiTip = true);
        }
      }
    } catch (_) {}
    await _startOrJoin();
  }

  Future<bool> _ensurePermissions() async {
    if (kIsWeb) return true;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return true;
    }
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) return false;
    if (defaultTargetPlatform == TargetPlatform.android) {
      // Best-effort Bluetooth headset routing permission on Android 12+.
      try {
        await Permission.bluetoothConnect.request();
      } catch (_) {}
    }
    return true;
  }

  AudioCaptureOptions _captureOptions(bool noiseCancel) {
    return AudioCaptureOptions(
      echoCancellation: true,
      noiseSuppression: noiseCancel,
      // When Noise Cancellation is OFF, disable aggressive gating/AGC/HPF/typing
      // filters so quiet words are never clipped.
      autoGainControl: noiseCancel,
      highPassFilter: noiseCancel,
      typingNoiseDetection: noiseCancel,
      // Keep mic stream warm on Mute/Unmute so first syllables are never clipped.
      stopAudioCaptureOnMute: false,
    );
  }

  Future<void> _startOrJoin() async {
    try {
      final hasMic = await _ensurePermissions();
      if (!hasMic) {
        _finishWithMessage('Microphone permission is required for audio calls.');
        return;
      }

      if (!kIsWeb) {
        try {
          await WakelockPlus.enable();
        } catch (_) {}
      }

      if (!mounted) return;
      setState(() => _statusText = _isIncoming ? 'Joining…' : 'Calling…');

      final payload = _isIncoming
          ? await CallService.joinCall(
              roomName: widget.incomingRoomName!,
              peerId: widget.peerId,
            )
          : await CallService.startAudioCall(
              calleeId: widget.peerId,
            );

      if (!mounted || _closing) {
        await CallService.endCall(
          peerId: widget.peerId,
          roomName: payload.roomName,
        );
        return;
      }

      _roomName = payload.roomName;
      _callId = payload.callId.isNotEmpty
          ? payload.callId
          : (widget.incomingCallId ?? payload.roomName);

      CallService.activeCall.value = ActiveCallSnapshot(
        callId: _callId!,
        roomName: payload.roomName,
        peerId: widget.peerId,
        peerName: widget.peerName,
        peerAvatarUrl: widget.peerAvatarUrl,
        isIncoming: _isIncoming,
      );

      final myUid = Supabase.instance.client.auth.currentUser?.id;
      if (myUid != null) {
        _subscribeToSignals(myUid, payload.roomName);
      }

      if (!_isIncoming) {
        setState(() => _statusText = 'Calling…');
        _startRingback();
        _ringTimeout = Timer(const Duration(seconds: 35), () {
          if (!_peerJoined && !_closing && mounted) {
            _hangUp(reason: 'missed', status: 'No answer');
          }
        });
      } else {
        // Guard against caller disappearing before callee enters room.
        _ringTimeout = Timer(const Duration(seconds: 25), () {
          if (!_peerJoined && !_closing && mounted) {
            _hangUp(reason: 'ended', status: 'Call ended');
          }
        });
      }

      final room = Room(
        roomOptions: RoomOptions(
          defaultAudioCaptureOptions: _captureOptions(_noiseCancellation),
          // Continuous speech: dtx=false prevents clipped word starts;
          // red=true recovers dropped packets on weak mobile networks.
          defaultAudioPublishOptions: const AudioPublishOptions(
            dtx: false,
            red: true,
            encoding: AudioEncoding(maxBitrate: 32000),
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
        ..on<TrackMutedEvent>((e) {
          if (e.participant is RemoteParticipant &&
              e.publication.kind == TrackType.AUDIO &&
              mounted) {
            setState(() => _peerMuted = true);
          }
        })
        ..on<TrackUnmutedEvent>((e) {
          if (e.participant is RemoteParticipant &&
              e.publication.kind == TrackType.AUDIO &&
              mounted) {
            setState(() => _peerMuted = false);
          }
        })
        ..on<AudioPlaybackStatusChanged>((e) {
          if (kIsWeb && mounted) {
            setState(() => _needsAudioUnlock = !e.isPlaying);
          }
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
            setState(() {
              _localQuality = ConnectionQuality.unknown;
              _statusText = _peerJoined ? 'Connected' : 'Ringing…';
            });
          }
        })
        ..on<RoomDisconnectedEvent>((_) {
          if (!_closing && mounted) {
            _closeScreen();
          }
        });

      await room.connect(payload.url, payload.token);

      if (!mounted || _closing) {
        await listener.dispose();
        await room.disconnect();
        await room.dispose();
        return;
      }

      _room = room;
      _roomListener = listener;

      try {
        await room.localParticipant?.setMicrophoneEnabled(
          true,
          audioCaptureOptions: _captureOptions(_noiseCancellation),
        );
      } catch (e) {
        if (kIsWeb) {
          final msg = e.toString().toLowerCase();
          if (msg.contains('notallowed') || msg.contains('permission')) {
            _finishWithMessage(
              'Microphone access denied in browser. Allow mic permission and retry.',
            );
            return;
          }
          if (msg.contains('notfound') || msg.contains('device')) {
            _finishWithMessage('No microphone found on this device.');
            return;
          }
        }
        rethrow;
      }

      if (kIsWeb && !room.canPlaybackAudio) {
        if (mounted) setState(() => _needsAudioUnlock = true);
      }

      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        try {
          await AudioManager.instance.setSpeakerOutputPreferred(
            _speakerOn,
            force: true,
          );
        } catch (_) {}
      }

      if (room.remoteParticipants.isNotEmpty) {
        _handlePeerJoined();
      }
    } on CallServiceException catch (e) {
      _finishWithMessage(e.message);
    } catch (_) {
      _finishWithMessage('Audio call could not connect.');
    }
  }

  void _startRingback() {
    _ringbackTimer?.cancel();
    _ringbackTimer = Timer.periodic(const Duration(milliseconds: 3500), (_) {
      if (!_peerJoined && !_closing && mounted) {
        CompletionSoundService.playCalmChime();
      }
    });
  }

  void _stopRingback() {
    _ringbackTimer?.cancel();
    _ringbackTimer = null;
  }

  void _subscribeToSignals(String myUid, String roomName) {
    final client = Supabase.instance.client;
    final old = _signalChannel;
    _signalChannel = null;
    if (old != null) {
      client.removeChannel(old);
    }

    // Matches the canonical private topic `call-signal-<uid>` used by CallService
    // and the `call-token` Edge Function.
    _signalChannel = client
        .channel(
          CallService.signalChannelName(myUid),
          opts: const RealtimeChannelConfig(private: true),
        )
        .onBroadcast(
          event: 'ringing',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            if (!mounted || _closing || _peerJoined) return;
            if (p['roomName'] != null && p['roomName'] != roomName) return;
            setState(() => _statusText = 'Ringing…');
          },
        )
        .onBroadcast(
          event: 'accept',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            if (!mounted || _closing || _peerJoined) return;
            if (p['roomName'] != null && p['roomName'] != roomName) return;
            _stopRingback();
            setState(() => _statusText = 'Connecting audio…');
          },
        )
        .onBroadcast(
          event: 'busy',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            if (!mounted || _closing) return;
            if (p['roomName'] != null && p['roomName'] != roomName) return;
            _finishWithMessage('${widget.peerName} is busy on another call.');
          },
        )
        .onBroadcast(
          event: 'end',
          callback: (raw) {
            final p = CallService.unwrapBroadcastPayload(raw);
            if (!mounted || _closing) return;
            if (p['roomName'] != null && p['roomName'] != roomName) return;
            final reason = p['reason'] as String?;
            _finishWithMessage(
              reason == 'declined' ? 'Call declined' : 'Call ended',
            );
          },
        )
        .subscribe();
  }

  void _handlePeerJoined() {
    if (_peerJoined || _closing || !mounted) return;
    _ringTimeout?.cancel();
    _stopRingback();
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
      await AudioManager.instance.setSpeakerOutputPreferred(
        next,
        force: true,
      );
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

      // In livekit_client 2.16.0, setMicrophoneEnabled() ignores new
      // AudioCaptureOptions on an existing publication — call restartTrack()
      // directly on the LocalAudioTrack to actually swap capture processing!
      final local = _room?.localParticipant;
      if (local != null) {
        for (final pub in local.audioTrackPublications) {
          final track = pub.track;
          if (track is LocalAudioTrack) {
            await track.restartTrack(_captureOptions(next));
          }
        }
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

  Future<void> _unlockWebAudio() async {
    try {
      await _room?.startAudio();
      if (mounted) setState(() => _needsAudioUnlock = false);
    } catch (_) {}
  }

  Future<void> _enableFullScreenIntentSetting() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_fsiPromptedPrefKey, true);
    } catch (_) {}
    await CallService.requestFullScreenIntent();
    if (mounted) setState(() => _showFsiTip = false);
  }

  void _minimizeCall() {
    if (_closing || _minimized) return;
    _minimized = true;
    CallService.isCallMinimized.value = true;
    CallService.isCallScreenVisible.value = false;
    final nav = Navigator.of(context);
    final route = ModalRoute.of(context);
    if (route != null && route.isCurrent && nav.canPop()) {
      nav.pop();
    }
  }

  void _restoreFromMiniBar() {
    if (_closing) return;
    _minimized = false;
    CallService.isCallMinimized.value = false;
    final nav = pageClockNavigatorKey.currentState;
    if (nav == null) return;
    nav.push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => AudioCallScreen(
          peerId: widget.peerId,
          peerName: widget.peerName,
          peerAvatarUrl: widget.peerAvatarUrl,
          incomingRoomName: _roomName,
          incomingCallId: _callId,
        ),
      ),
    );
  }

  Future<void> _hangUp({
    String reason = 'ended',
    String status = 'Call ended',
  }) async {
    if (_closing) return;
    _closing = true;
    _ringTimeout?.cancel();
    _stopRingback();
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
    _stopRingback();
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
    CallService.activeCall.value = null;
    CallService.isCallMinimized.value = false;
    CallService.isCallScreenVisible.value = false;
    CallService.registerActiveCallCallbacks(onRestore: null, onHangUp: null);
    if (!mounted) return;
    final route = ModalRoute.of(context);
    final nav = Navigator.of(context);
    if (route != null && route.isActive) {
      nav.removeRoute(route);
    }
  }

  Future<void> _disposeRoom() async {
    if (!kIsWeb) {
      try {
        await WakelockPlus.disable();
      } catch (_) {}
    }
    final old = _signalChannel;
    _signalChannel = null;
    if (old != null) {
      try {
        await Supabase.instance.client.removeChannel(old);
      } catch (_) {}
    }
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
    // When minimized, keep the call alive in background; otherwise tear down.
    if (!_minimized) {
      _closing = true;
      _ringTimeout?.cancel();
      _stopRingback();
      _durationTimer?.cancel();
      _disposeRoom();
      if (CallService.activeCall.value?.roomName == _roomName) {
        CallService.activeCall.value = null;
        CallService.isCallMinimized.value = false;
        CallService.isCallScreenVisible.value = false;
        CallService.registerActiveCallCallbacks(onRestore: null, onHangUp: null);
      }
    }
    _pulseController.dispose();
    super.dispose();
  }

  String _formatDuration(int total) {
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _initials(String name) {
    final parts =
        name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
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
        if (!didPop) _minimizeCall();
      },
      child: Scaffold(
        backgroundColor: bg,
        body: SafeArea(
          child: Column(
            children: [
              // Top bar: minimize + status + separate local/peer signal bars
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Minimize call',
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: Colors.white70,
                        size: 28,
                      ),
                      onPressed: _minimizeCall,
                    ),
                    const SizedBox(width: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: (_peerJoined ? emerald : accent)
                            .withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: (_peerJoined ? emerald : accent)
                              .withValues(alpha: 0.35),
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
                          const SizedBox(width: 5),
                          Text(
                            _peerJoined ? 'Connected' : 'Audio',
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
                    _SignalStrengthBadge(
                      labelPrefix: 'You',
                      quality: _localQuality,
                    ),
                    if (_peerJoined) ...[
                      const SizedBox(width: 6),
                      _SignalStrengthBadge(
                        labelPrefix: 'Peer',
                        quality: _peerQuality,
                      ),
                    ],
                  ],
                ),
              ),

              if (_needsAudioUnlock)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: ActionChip(
                    avatar: const Icon(Icons.volume_up_rounded, size: 16),
                    label: const Text('Tap to enable call audio'),
                    onPressed: _unlockWebAudio,
                  ),
                ),

              if (_showFsiTip)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Material(
                    color: const Color(0xFF1F2937),
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: _enableFullScreenIntentSetting,
                      child: const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.fullscreen_rounded,
                              size: 16,
                              color: Color(0xFFFF7A18),
                            ),
                            SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                'Allow full-screen incoming calls on lock screen',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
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
                            color: (_peerJoined ? emerald : accent)
                                .withValues(alpha: 0.45),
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
              if (_peerMuted) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.mic_off_rounded, size: 13, color: Colors.white70),
                      SizedBox(width: 5),
                      Text(
                        'Muted',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white70,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 10),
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
                          label: _speakerOn ? 'Speaker ON' : 'Earpiece',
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
  const _SignalStrengthBadge({
    required this.labelPrefix,
    required this.quality,
  });

  final String labelPrefix;
  final ConnectionQuality quality;

  @override
  Widget build(BuildContext context) {
    final (int bars, Color color, String label) = switch (quality) {
      ConnectionQuality.excellent => (4, const Color(0xFF22C55E), 'Strong'),
      ConnectionQuality.good => (3, const Color(0xFF4ADE80), 'Good'),
      ConnectionQuality.poor => (2, const Color(0xFFF59E0B), 'Weak'),
      ConnectionQuality.lost => (1, const Color(0xFFEF4444), 'Poor'),
      ConnectionQuality.unknown => (2, const Color(0xFF7D8A9E), '…'),
    };

    return Tooltip(
      message: '$labelPrefix network: $label',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 12,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: List.generate(4, (i) {
                  final active = i < bars;
                  return Container(
                    width: 2.5,
                    height: 4.0 + (i * 2.5),
                    margin: EdgeInsets.only(right: i < 3 ? 1.5 : 0),
                    decoration: BoxDecoration(
                      color: active ? color : Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  );
                }),
              ),
            ),
            const SizedBox(width: 5),
            Text(
              labelPrefix,
              style: TextStyle(
                fontSize: 10,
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
