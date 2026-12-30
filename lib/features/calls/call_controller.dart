import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/services/completion_sound_service.dart';
import 'audio_call_screen.dart';
import 'call_service.dart';

const _noiseCancellationPrefKey = 'call_noise_suppression_enabled';
const _fsiPromptedPrefKey = 'call_fsi_prompted_once';

enum CallPhase {
  idle,
  starting,
  calling,
  ringing,
  connecting,
  connected,
  reconnecting,
  ending,
}

/// Singleton owner of the active ephemeral LiveKit audio call.
///
/// Fixing the root cause of Minimize → Restore double-joins, zombie mini-bars,
/// signal channel collisions, and glare races: `AudioCallScreen` and the
/// floating mini-bar are pure reactive views over this single controller.
class CallController extends ChangeNotifier {
  CallController._();

  static final CallController instance = CallController._();

  Room? _room;
  EventsListener<RoomEvent>? _roomListener;
  Timer? _durationTimer;
  Timer? _ringTimeout;
  Future<void>? _cleanupFuture;
  Timer? _reconnectTimeout;
  Timer? _ringbackTimer;
  Timer? _ringRetryTimer;
  bool _ringAckReceived = false;

  bool _openingGuard = false;
  bool _togglingMute = false;
  bool _togglingSpeaker = false;
  bool _togglingNoise = false;
  bool _ncTouchedByUser = false;
  bool _pendingNcRestart = false;
  bool _promptingFsi = false;
  bool _disposing = false;
  int _callGen = 0;
  Route<void>? _callRoute;

  CallPhase phase = CallPhase.idle;
  String? callId;
  String? roomName;
  String? peerId;
  String peerName = '';
  String? peerAvatarUrl;
  bool isIncoming = false;

  bool isMinimized = false;
  bool isScreenVisible = false;
  bool muted = false;
  bool peerMuted = false;
  bool speakerOn = false; // Default earpiece on phones.
  bool noiseCancellation = true;
  bool peerSpeaking = false;
  bool localSpeaking = false;
  bool needsAudioUnlock = false;
  bool showFsiTip = false;
  int elapsedSeconds = 0;

  ConnectionQuality localQuality = ConnectionQuality.unknown;
  ConnectionQuality peerQuality = ConnectionQuality.unknown;

  bool get hasActiveCall =>
      phase != CallPhase.idle && phase != CallPhase.ending;
  bool get isConnected =>
      phase == CallPhase.connected || phase == CallPhase.reconnecting;
  bool get isRingingOrCalling =>
      phase == CallPhase.starting ||
      phase == CallPhase.calling ||
      phase == CallPhase.ringing ||
      phase == CallPhase.connecting;

  String get formattedDuration {
    final m = (elapsedSeconds ~/ 60).toString().padLeft(2, '0');
    final s = (elapsedSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String get statusLabel {
    return switch (phase) {
      CallPhase.idle => '',
      CallPhase.starting => isIncoming ? 'Joining…' : 'Calling…',
      CallPhase.calling => 'Calling…',
      CallPhase.ringing => 'Ringing…',
      CallPhase.connecting => 'Connecting…',
      CallPhase.connected => formattedDuration,
      CallPhase.reconnecting => 'Reconnecting…',
      CallPhase.ending => 'Call ended',
    };
  }

  ConnectionQuality get worstQuality {
    int rank(ConnectionQuality q) => switch (q) {
          ConnectionQuality.excellent => 4,
          ConnectionQuality.good => 3,
          ConnectionQuality.poor => 2,
          ConnectionQuality.lost => 1,
          ConnectionQuality.unknown => 0,
        };
    final lr = rank(localQuality);
    final pr = rank(peerQuality);
    if (lr == 0 && pr == 0) return ConnectionQuality.unknown;
    if (lr == 0) return peerQuality;
    if (pr == 0) return localQuality;
    return lr <= pr ? localQuality : peerQuality;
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
      // Keep mic warm during mute/unmute so first syllables are never lost.
      stopAudioCaptureOnMute: false,
    );
  }

  Future<void> startOrJoinCall({
    required BuildContext context,
    required String peerId,
    required String peerName,
    String? peerAvatarUrl,
    String? incomingRoomName,
    String? incomingCallId,
    bool acceptedFromCallKit = false,
  }) async {
    // Synchronous guard prevents rapid double-taps from creating 2 rooms.
    if (_openingGuard) return;
    final pendingCleanup = _cleanupFuture;
    if (pendingCleanup != null) await pendingCleanup;
    if (_openingGuard) return;
    if (hasActiveCall) {
      if (isMinimized) {
        restoreCallScreen();
      }
      return;
    }

    _openingGuard = true;
    this.peerId = peerId;
    this.peerName = peerName.trim().isEmpty ? 'Friend' : peerName.trim();
    final trimmedAvatar = peerAvatarUrl?.trim();
    this.peerAvatarUrl =
        (trimmedAvatar != null && trimmedAvatar.isNotEmpty)
            ? trimmedAvatar
            : null;
    isIncoming = incomingRoomName != null;
    callId = incomingCallId;
    roomName = incomingRoomName;
    phase = CallPhase.starting;
    isMinimized = false;
    isScreenVisible = true;
    muted = false;
    peerMuted = false;
    speakerOn = false;
    peerSpeaking = false;
    localSpeaking = false;
    needsAudioUnlock = false;
    showFsiTip = false;
    elapsedSeconds = 0;
    localQuality = ConnectionQuality.unknown;
    peerQuality = ConnectionQuality.unknown;
    _disposing = false;
    final gen = ++_callGen;
    notifyListeners();

    final nav = pageClockNavigatorKey.currentState ??
        Navigator.of(context, rootNavigator: true);

    // Push the lightweight view immediately for snappy feedback (replace if glare).
    if (_callRoute == null || !(_callRoute?.isActive ?? false)) {
      final route = MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => const AudioCallScreen(),
      );
      _callRoute = route;
      nav.push(route);
    }

    _connectInBackground(
      incomingRoomName: incomingRoomName,
      acceptedFromCallKit: acceptedFromCallKit,
      gen: gen,
    );
  }

  Future<void> _connectInBackground({
    String? incomingRoomName,
    bool acceptedFromCallKit = false,
    required int gen,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedNoise = prefs.getBool(_noiseCancellationPrefKey);
      if (savedNoise != null && !_ncTouchedByUser) {
        noiseCancellation = savedNoise;
      }
      if (CallService.isAndroid &&
          !(prefs.getBool(_fsiPromptedPrefKey) ?? false)) {
        final canFsi = await CallService.canUseFullScreenIntent();
        if (!canFsi) {
          showFsiTip = true;
        }
      }
      if (_disposing || gen != _callGen) return;
      notifyListeners();

      final hasMic = await _ensurePermissions();
      if (_disposing || gen != _callGen) return;
      if (!hasMic) {
        _terminate(
          message: 'Microphone permission is required for audio calls.',
          notifyPeer: incomingRoomName != null,
          reason: 'declined',
        );
        return;
      }

      if (!kIsWeb) {
        try {
          await WakelockPlus.enable();
        } catch (_) {}
      }

      final targetPeerId = peerId!;
      final payload = incomingRoomName != null
          ? await CallService.joinCall(
              roomName: incomingRoomName,
              peerId: targetPeerId,
            )
          : await CallService.startAudioCall(calleeId: targetPeerId);

      if (_disposing || gen != _callGen) {
        unawaited(
          CallService.endCall(peerId: targetPeerId, roomName: payload.roomName),
        );
        return;
      }

      roomName = payload.roomName;
      callId = payload.callId.isNotEmpty
          ? payload.callId
          : (callId ?? payload.roomName);

      // Keep a persistent Android ongoing-call notification + phoneCall/mic FGS
      // alive for outgoing and in-app-accepted calls (CallKit-accepted calls
      // already started it inside CallkitNotificationService).
      if (!acceptedFromCallKit && CallService.isAndroid) {
        unawaited(
          CallService.startOngoingCallKit(
            callId: callId!,
            roomName: payload.roomName,
            peerId: targetPeerId,
            peerName: peerName,
            peerAvatar: peerAvatarUrl,
          ),
        );
      }

      if (!isIncoming) {
        phase = CallPhase.calling;
        _ringAckReceived = false;
        _startRingback();
        _startRingRetry(targetPeerId, payload.roomName);
        _ringTimeout?.cancel();
        _ringTimeout = Timer(const Duration(seconds: 35), () {
          if (!isConnected && !_disposing) {
            _terminate(
              message: 'No answer',
              notifyPeer: true,
              reason: 'missed',
            );
          }
        });
      } else {
        phase = CallPhase.connecting;
        _ringTimeout?.cancel();
        _ringTimeout = Timer(const Duration(seconds: 25), () {
          if (!isConnected && !_disposing) {
            _terminate(
              message: 'Call ended',
              notifyPeer: true,
              reason: 'ended',
            );
          }
        });
      }
      notifyListeners();

      final room = Room(
        roomOptions: RoomOptions(
          defaultAudioCaptureOptions: _captureOptions(noiseCancellation),
          // Continuous clear speech: dtx=false prevents clipping soft words;
          // red=true recovers packet loss on weak mobile links.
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
          if (!_disposing) {
            _terminate(message: 'Call ended', notifyPeer: false, reason: 'ended');
          }
        })
        ..on<ParticipantConnectionQualityUpdatedEvent>((e) {
          if (_disposing) return;
          if (e.participant is LocalParticipant) {
            localQuality = e.connectionQuality;
          } else {
            peerQuality = e.connectionQuality;
          }
          notifyListeners();
        })
        ..on<ActiveSpeakersChangedEvent>((e) {
          if (_disposing) return;
          final local = e.speakers.any((p) => p is LocalParticipant);
          final remote = e.speakers.any((p) => p is RemoteParticipant);
          if (local != localSpeaking || remote != peerSpeaking) {
            localSpeaking = local;
            peerSpeaking = remote;
            notifyListeners();
          }
        })
        ..on<TrackMutedEvent>((e) {
          if (e.participant is RemoteParticipant &&
              e.publication.kind == TrackType.AUDIO) {
            peerMuted = true;
            peerSpeaking = false;
            notifyListeners();
          }
        })
        ..on<TrackUnmutedEvent>((e) {
          if (e.participant is RemoteParticipant &&
              e.publication.kind == TrackType.AUDIO) {
            peerMuted = false;
            notifyListeners();
          }
        })
        ..on<AudioPlaybackStatusChanged>((e) {
          if (kIsWeb) {
            final hasRemoteAudio = room.remoteParticipants.values.any(
              (p) => p.audioTrackPublications.isNotEmpty,
            );
            needsAudioUnlock = !e.isPlaying && hasRemoteAudio;
            notifyListeners();
          }
        })
        ..on<RoomReconnectingEvent>((_) {
          if (!_disposing && isConnected) {
            phase = CallPhase.reconnecting;
            localQuality = ConnectionQuality.lost;
            _reconnectTimeout?.cancel();
            _reconnectTimeout = Timer(const Duration(seconds: 25), () {
              if (!_disposing && phase == CallPhase.reconnecting) {
                _terminate(
                  message: 'Connection lost. Please retry.',
                  notifyPeer: false,
                  reason: 'ended',
                );
              }
            });
            notifyListeners();
          }
        })
        ..on<RoomReconnectedEvent>((_) {
          if (!_disposing) {
            _reconnectTimeout?.cancel();
            _reconnectTimeout = null;
            localQuality = ConnectionQuality.unknown;
            phase = elapsedSeconds > 0 || room.remoteParticipants.isNotEmpty
                ? CallPhase.connected
                : (isIncoming ? CallPhase.connecting : CallPhase.ringing);
            notifyListeners();
          }
        })
        ..on<RoomDisconnectedEvent>((_) {
          if (!_disposing) {
            _terminate(message: null, notifyPeer: false);
          }
        });

      await room
          .connect(payload.url, payload.token)
          .timeout(const Duration(seconds: 15));

      if (_disposing || gen != _callGen) {
        await listener.dispose();
        await room.disconnect();
        await room.dispose();
        return;
      }

      _room = room;
      _roomListener = listener;

      try {
        await room.localParticipant?.setMicrophoneEnabled(
          !muted,
          audioCaptureOptions: _captureOptions(noiseCancellation),
        );
      } catch (e) {
        if (kIsWeb) {
          final msg = e.toString().toLowerCase();
          if (msg.contains('notallowed') || msg.contains('permission')) {
            _terminate(
              message:
                  'Microphone access denied in browser. Allow mic permission and retry.',
              notifyPeer: true,
              reason: 'declined',
            );
            return;
          }
          if (msg.contains('notfound') || msg.contains('device')) {
            _terminate(
              message: 'No microphone found on this device.',
              notifyPeer: true,
              reason: 'declined',
            );
            return;
          }
        }
        rethrow;
      }

      if (kIsWeb && !room.canPlaybackAudio) {
        needsAudioUnlock = true;
        notifyListeners();
      }

      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        try {
          await AudioManager.instance.setSpeakerOutputPreferred(
            speakerOn,
            force: false,
          );
        } catch (_) {}
      }

      if (room.remoteParticipants.isNotEmpty) {
        _handlePeerJoined();
      }
    } on CallServiceException catch (e) {
      _terminate(message: e.message, notifyPeer: false);
    } on TimeoutException {
      _terminate(
        message: 'Connection timed out. Check your internet and retry.',
        notifyPeer: true,
        reason: 'ended',
      );
    } catch (_) {
      _terminate(
        message: 'Audio call could not connect.',
        notifyPeer: true,
        reason: 'ended',
      );
    } finally {
      _openingGuard = false;
    }
  }

  // Forwarded from the single `call-signal-<uid>` channel in IncomingCallListener.
  void onRingingAck(String? incomingRoom) {
    if (_disposing || isConnected) return;
    if (incomingRoom == null || incomingRoom.isEmpty || incomingRoom != roomName) return;
    _ringAckReceived = true;
    _stopRingRetry();
    if (phase == CallPhase.calling || phase == CallPhase.starting) {
      phase = CallPhase.ringing;
      notifyListeners();
    }
  }

  void onPeerAccepted(String? incomingRoom) {
    if (_disposing || isConnected) return;
    if (incomingRoom == null || incomingRoom.isEmpty || incomingRoom != roomName) return;
    _ringAckReceived = true;
    _stopRingRetry();
    _stopRingback();
    // The peer accepted, so the ringing deadline no longer applies. Keep a
    // separate bounded connection deadline until media joins.
    _ringTimeout?.cancel();
    _ringTimeout = Timer(const Duration(seconds: 25), () {
      if (!isConnected && !_disposing) {
        _terminate(
          message: 'Call connection timed out. Please retry.',
          notifyPeer: true,
          reason: 'ended',
        );
      }
    });
    phase = CallPhase.connecting;
    notifyListeners();
  }

  void onPeerBusy(String? incomingRoom) {
    if (_disposing) return;
    if (incomingRoom == null || incomingRoom.isEmpty || incomingRoom != roomName) return;
    _terminate(
      message: '$peerName is busy on another call.',
      notifyPeer: false,
    );
  }

  void onPeerEnded(String? incomingRoom, String? reason) {
    if (_disposing || !hasActiveCall) return;
    if (incomingRoom == null || incomingRoom.isEmpty || incomingRoom != roomName) return;
    _terminate(
      message: reason == 'declined' ? 'Call declined' : 'Call ended',
      notifyPeer: false,
    );
  }

  /// Glare resolution: if we are calling the same friend who simultaneously
  /// called us (and their userId is lower), switch smoothly into their room.
  Future<void> switchForGlare({
    required String winningRoomName,
    required String winningCallId,
  }) async {
    if (_disposing || !hasActiveCall) return;
    final pId = peerId;
    final pName = peerName;
    final pAvatar = peerAvatarUrl;
    if (pId == null) return;

    _terminate(message: null, notifyPeer: true, reason: 'cancelled', popScreen: false);
    // Allow cleanup tick before re-joining the winning room.
    await (_cleanupFuture ?? Future<void>.value());
    final ctx = pageClockNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    await startOrJoinCall(
      context: ctx,
      peerId: pId,
      peerName: pName,
      peerAvatarUrl: pAvatar,
      incomingRoomName: winningRoomName,
      incomingCallId: winningCallId,
    );
  }

  void _handlePeerJoined() {
    if (_disposing || phase == CallPhase.connected) return;
    _ringTimeout?.cancel();
    _stopRingRetry();
    _stopRingback();
    phase = CallPhase.connected;
    final cId = callId;
    if (cId != null && cId.isNotEmpty) {
      unawaited(CallService.setCallConnected(cId));
    }
    notifyListeners();
    _durationTimer?.cancel();
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (phase == CallPhase.connected) {
        elapsedSeconds++;
        notifyListeners();
      }
    });
  }

  // Re-send ephemeral `ring` Broadcast every 2.5s until callee ACKs ringing.
  // If the callee manually opens PageClock mid-call, they pop the incoming call
  // within <= 2.5s with ZERO database call history!
  void _startRingRetry(String targetPeerId, String activeRoomName) {
    _ringRetryTimer?.cancel();
    _ringRetryTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (_disposing || isConnected || _ringAckReceived) {
        _stopRingRetry();
        return;
      }
      if (roomName != activeRoomName) {
        _stopRingRetry();
        return;
      }
      unawaited(
        CallService.retryRing(
          peerId: targetPeerId,
          roomName: activeRoomName,
        ),
      );
    });
  }

  void _stopRingRetry() {
    _ringRetryTimer?.cancel();
    _ringRetryTimer = null;
  }

  void _startRingback() {
    _ringbackTimer?.cancel();
    if (!isConnected && !_disposing) {
      CompletionSoundService.playCalmChime();
    }
    _ringbackTimer = Timer.periodic(const Duration(milliseconds: 3500), (_) {
      if (!isConnected && !_disposing) {
        CompletionSoundService.playCalmChime();
      }
    });
  }

  void _stopRingback() {
    _ringbackTimer?.cancel();
    _ringbackTimer = null;
    CompletionSoundService.stopPreview();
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
      try {
        await Permission.bluetoothConnect.request();
      } catch (_) {}
    }
    return true;
  }

  Future<void> toggleMute() async {
    if (_togglingMute || _disposing) return;
    _togglingMute = true;
    final next = !muted;
    muted = next;
    if (next) localSpeaking = false;
    notifyListeners();
    try {
      await _room?.localParticipant?.setMicrophoneEnabled(!next);
      // C5: Apply deferred NC capture options once unmuting.
      if (!next && _pendingNcRestart) {
        _pendingNcRestart = false;
        final local = _room?.localParticipant;
        if (local != null) {
          for (final pub in local.audioTrackPublications) {
            final track = pub.track;
            if (track is LocalAudioTrack) {
              await track.restartTrack(_captureOptions(noiseCancellation));
            }
          }
        }
      }
    } catch (_) {
      muted = !next;
      notifyListeners();
    } finally {
      _togglingMute = false;
    }
  }

  Future<void> toggleSpeaker() async {
    if (kIsWeb || _togglingSpeaker || _disposing) return;
    _togglingSpeaker = true;
    final next = !speakerOn;
    speakerOn = next;
    notifyListeners();
    try {
      // M2: Do not force speaker over Bluetooth/wired headsets.
      await AudioManager.instance.setSpeakerOutputPreferred(
        next,
        force: false,
      );
    } catch (_) {
      speakerOn = !next;
      notifyListeners();
    } finally {
      _togglingSpeaker = false;
    }
  }

  Future<void> toggleNoiseCancellation() async {
    if (_togglingNoise || _disposing) return;
    _togglingNoise = true;
    _ncTouchedByUser = true;
    final prev = noiseCancellation;
    final next = !prev;
    noiseCancellation = next;
    notifyListeners();
    try {
      // C5: livekit_client 2.16.0 restartTrack() creates an enabled track and
      // drops muted state! If muted, defer restart until unmute so zero audio leaks.
      if (muted) {
        _pendingNcRestart = true;
      } else {
        final local = _room?.localParticipant;
        if (local != null) {
          for (final pub in local.audioTrackPublications) {
            final track = pub.track;
            if (track is LocalAudioTrack) {
              await track.restartTrack(_captureOptions(next));
            }
          }
        }
      }
      // M8: Persist preference ONLY after restartTrack succeeds.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_noiseCancellationPrefKey, next);
    } catch (_) {
      noiseCancellation = prev;
      notifyListeners();
    } finally {
      _togglingNoise = false;
    }
  }

  Future<void> unlockWebAudio() async {
    try {
      await _room?.startAudio();
      needsAudioUnlock = !(_room?.canPlaybackAudio ?? true);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> requestFullScreenIntentTip() async {
    if (_promptingFsi) return;
    _promptingFsi = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_fsiPromptedPrefKey, true);
      await CallService.requestFullScreenIntent();
      showFsiTip = false;
      notifyListeners();
    } finally {
      _promptingFsi = false;
    }
  }

  void minimizeCallScreen() {
    if (!hasActiveCall || isMinimized) return;
    isMinimized = true;
    isScreenVisible = false;
    notifyListeners();
    final nav = pageClockNavigatorKey.currentState;
    final route = _callRoute;
    _callRoute = null;
    if (nav != null && route != null && route.isActive) {
      nav.removeRoute(route);
    }
  }

  void restoreCallScreen() {
    if (!hasActiveCall || isScreenVisible) return;
    if (_callRoute != null && (_callRoute!.isActive)) return;
    isMinimized = false;
    isScreenVisible = true;
    notifyListeners();
    final nav = pageClockNavigatorKey.currentState;
    if (nav == null) return;
    final route = MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => const AudioCallScreen(),
    );
    _callRoute = route;
    nav.push(route);
  }

  void hangUp({String reason = 'ended'}) {
    _terminate(message: null, notifyPeer: true, reason: reason);
  }

  void _terminate({
    String? message,
    required bool notifyPeer,
    String reason = 'ended',
    bool popScreen = true,
  }) {
    if (_disposing) return;
    _disposing = true;
    _openingGuard = false;
    _ringTimeout?.cancel();
    _ringTimeout = null;
    _reconnectTimeout?.cancel();
    _reconnectTimeout = null;
    _stopRingRetry();
    _stopRingback();
    _ringAckReceived = false;
    _durationTimer?.cancel();
    _durationTimer = null;

    final pId = peerId;
    final rName = roomName;
    final cId = callId;
    final wasVisible = isScreenVisible;

    phase = CallPhase.idle;
    isMinimized = false;
    isScreenVisible = false;
    peerSpeaking = false;
    localSpeaking = false;
    needsAudioUnlock = false;
    showFsiTip = false;
    callId = null;
    roomName = null;
    peerId = null;
    notifyListeners();

    // Non-blocking remote notification & cleanup so hangup feels instant.
    if (notifyPeer && pId != null && rName != null) {
      unawaited(CallService.endCall(peerId: pId, roomName: rName, reason: reason));
    }
    if ((cId != null && cId.isNotEmpty) || (rName != null && rName.isNotEmpty)) {
      unawaited(CallService.dismissCallKit(
        cId,
        suppressDeclineEvent: true,
        suppressEndEvent: true,
        roomName: rName,
      ));
    }
    final listener = _roomListener;
    _roomListener = null;
    final room = _room;
    _room = null;
    late final Future<void> cleanup;
    cleanup = _cleanupRoom(listener, room).whenComplete(() {
      if (identical(_cleanupFuture, cleanup)) {
        _cleanupFuture = null;
      }
    });
    _cleanupFuture = cleanup;
    unawaited(cleanup);

    if (popScreen && wasVisible) {
      final nav = pageClockNavigatorKey.currentState;
      final route = _callRoute;
      _callRoute = null;
      if (nav != null && route != null && route.isActive) {
        nav.removeRoute(route);
      }
    }

    if (message != null && message.isNotEmpty) {
      final ctx = pageClockNavigatorKey.currentContext;
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(message),
          ),
        );
      }
    }
  }

  Future<void> _cleanupRoom(
    EventsListener<RoomEvent>? listener,
    Room? room,
  ) async {
    if (!kIsWeb) {
      try {
        await WakelockPlus.disable().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    if (listener != null) {
      try {
        await listener.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    if (room != null) {
      try {
        await room.disconnect().timeout(const Duration(seconds: 4));
      } catch (_) {}
      try {
        await room.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
  }
}
