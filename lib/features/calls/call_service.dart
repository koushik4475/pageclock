import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/android_params.dart';
import 'package:flutter_callkit_incoming/entities/call_kit_params.dart';
import 'package:flutter_callkit_incoming/entities/notification_params.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Root navigator key so CallKit/FCM answers and incoming-call overlays can
/// push `AudioCallScreen` from anywhere — even above Chat or on cold start.
final GlobalKey<NavigatorState> pageClockNavigatorKey =
    GlobalKey<NavigatorState>();

/// Emoji-safe initials extractor (never splits UTF-16 surrogate pairs).
String callInitialsOf(String name) {
  final parts =
      name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
  if (parts.isEmpty) return '?';
  final first = String.fromCharCode(parts.first.runes.first).toUpperCase();
  if (parts.length == 1) return first;
  final last = String.fromCharCode(parts.last.runes.first).toUpperCase();
  return '$first$last';
}

/// Ephemeral LiveKit join credentials — calls are NEVER stored in the database.
class CallJoinPayload {
  const CallJoinPayload({
    required this.callId,
    required this.roomName,
    required this.expiresAt,
    required this.url,
    required this.token,
  });

  final String callId;
  final String roomName;
  final int expiresAt;
  final String url;
  final String token;
}

class CallServiceException implements Exception {
  const CallServiceException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Stateless RPC & CallKit helper for ephemeral LiveKit calls.
/// All runtime call state lives inside `CallController.instance`.
///
/// ZERO call records are stored in Postgres.
class CallService {
  CallService._();

  static SupabaseClient get _client => Supabase.instance.client;

  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static String signalChannelName(String userId) => 'call-signal-$userId';

  /// Safely unwraps Supabase Realtime Broadcast payloads whether delivered flat
  /// or nested inside an outer `{ payload: { ... } }` envelope.
  static Map<String, dynamic> unwrapBroadcastPayload(
    Map<String, dynamic> raw,
  ) {
    final inner = raw['payload'];
    if (inner is Map) {
      return Map<String, dynamic>.from(inner);
    }
    return raw;
  }

  static Future<CallJoinPayload> startAudioCall({
    required String calleeId,
  }) {
    return _invokeJoin(
      body: {
        'action': 'start',
        'calleeId': calleeId,
      },
    );
  }

  static Future<CallJoinPayload> joinCall({
    required String roomName,
    required String peerId,
  }) {
    return _invokeJoin(
      body: {
        'action': 'join',
        'roomName': roomName,
        'peerId': peerId,
      },
    );
  }

  static Future<void> retryRing({
    required String peerId,
    required String roomName,
  }) async {
    try {
      await _client.functions
          .invoke(
            'call-token',
            body: {
              'action': 'retry_ring',
              'peerId': peerId,
              'roomName': roomName,
            },
          )
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  static Future<void> sendRingingAck({
    required String peerId,
    required String roomName,
  }) async {
    try {
      await _client.functions.invoke(
        'call-token',
        body: {
          'action': 'ringing',
          'peerId': peerId,
          'roomName': roomName,
        },
      );
    } catch (_) {}
  }

  static Future<void> sendBusy({
    required String peerId,
    required String roomName,
  }) async {
    try {
      await _client.functions.invoke(
        'call-token',
        body: {
          'action': 'busy',
          'peerId': peerId,
          'roomName': roomName,
        },
      );
    } catch (_) {}
  }

  static Future<void> endCall({
    required String peerId,
    required String roomName,
    String reason = 'ended',
  }) async {
    try {
      await _client.functions
          .invoke(
            'call-token',
            body: {
              'action': 'end',
              'peerId': peerId,
              'roomName': roomName,
              'reason': reason,
            },
          )
          .timeout(const Duration(seconds: 6));
    } catch (_) {
      // Best-effort server relay + push dismissal; never crash on hangup.
    }
  }

  static final Set<String> _inFlightShowIds = {};

  /// Checks Android's shared `ACTIVE_CALLS` store (works across BOTH the
  /// background FCM isolate and the main UI isolate!).
  static Future<bool> isCallActiveInCallKit(
    String callId, {
    String? roomName,
  }) async {
    if (!isAndroid) return false;
    try {
      final calls = await FlutterCallkitIncoming.activeCalls();
      for (final call in calls) {
        if (call.id == callId) return true;
        final extra = call.extra;
        if (roomName != null &&
            roomName.isNotEmpty &&
            extra != null &&
            (extra['roomName'] as String?) == roomName) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Silently hides the CallKit notification/heads-up popup AND stops its
  /// ringtone WITHOUT broadcasting `ACTION_CALL_DECLINE` across isolates.
  static Future<void> hideCallKitPopup(
    String? callId, {
    String? roomName,
  }) async {
    if (!isAndroid) return;
    try {
      if (callId != null && callId.isNotEmpty) {
        await FlutterCallkitIncoming.hideCallkitIncoming(
          CallKitParams(id: callId),
        );
      }
      if (roomName != null && roomName.isNotEmpty) {
        final calls = await FlutterCallkitIncoming.activeCalls();
        for (final call in calls) {
          final extra = call.extra;
          if (extra != null && (extra['roomName'] as String?) == roomName) {
            if (call.id != callId) {
              await FlutterCallkitIncoming.hideCallkitIncoming(
                CallKitParams(id: call.id),
              );
            }
          }
        }
      }
    } catch (_) {}
  }

  static Future<bool> showCallKitIncoming({
    required String callId,
    required String roomName,
    required String callerId,
    required String callerName,
    String? callerAvatar,
    required int expiresAtMs,
  }) async {
    if (!isAndroid) return false;
    final remainingMs = expiresAtMs - DateTime.now().millisecondsSinceEpoch;
    if (remainingMs <= 1500) return false;

    // Cross-isolate & same-isolate deduplication: NEVER post a 2nd CallKit
    // notification or heads-up Accept/Decline popup for the same call!
    final addedCall = _inFlightShowIds.add(callId);
    if (!addedCall) return true;
    final addedRoom = _inFlightShowIds.add(roomName);
    if (!addedRoom) {
      _inFlightShowIds.remove(callId);
      return true;
    }
    try {
      if (await isCallActiveInCallKit(callId, roomName: roomName)) {
        return true;
      }

      final safeName = callerName.trim().isEmpty ? 'Friend' : callerName.trim();
      final trimmedAvatar = callerAvatar?.trim();
      final safeAvatar =
          (trimmedAvatar != null && trimmedAvatar.startsWith('https://'))
              ? trimmedAvatar
              : null;

      await FlutterCallkitIncoming.showCallkitIncoming(
        CallKitParams(
          id: callId,
          nameCaller: safeName,
          appName: 'PageClock',
          avatar: safeAvatar,
          handle: 'PageClock Audio',
          type: 0, // 0 = audio call
          duration: remainingMs.clamp(5000, 35000),
          missedCallNotification: const NotificationParams(
            showNotification: true,
            isShowCallback: false,
            subtitle: 'Missed audio call',
          ),
          callingNotification: const NotificationParams(
            showNotification: true,
            isShowCallback: false,
            subtitle: 'Ongoing audio call',
          ),
          extra: <String, dynamic>{
            'callId': callId,
            'roomName': roomName,
            'callerId': callerId,
            'callerName': safeName,
            'callerAvatar': safeAvatar ?? '',
            'expiresAt': expiresAtMs,
          },
          android: const AndroidParams(
            isCustomNotification: false,
            isShowLogo: false,
            isShowCallID: true, // Displays "PageClock Audio" on lock screen.
            isShowFullLockedScreen: true,
            // CRITICAL (flutter_callkit_incoming 3.1.6 Issue #873):
            // Must be FALSE so CallkitNotificationManager posts CallStyle +
            // setFullScreenIntent + ringtone + vibration + ACTIVE_CALLS entry.
            isFullScreen: false,
            isImportant: true,
            ringtonePath: 'calm',
            backgroundColor: '#0C1017',
            actionColor: '#22C55E',
            textColor: '#FFFFFF',
            textAccept: 'Accept',
            textDecline: 'Decline',
            incomingCallNotificationChannelName: 'Incoming audio calls',
            missedCallNotificationChannelName: 'Missed calls',
          ),
        ),
      );
      return true;
    } catch (e) {
      debugPrint('[CallService] showCallKitIncoming failed: $e');
      return false;
    } finally {
      _inFlightShowIds.remove(callId);
      _inFlightShowIds.remove(roomName);
    }
  }

  static final Set<String> _suppressedDeclineIds = {};
  static final Set<String> _suppressedEndIds = {};

  static void suppressNextDecline(String? callId) {
    if (callId == null || callId.isEmpty) return;
    _suppressedDeclineIds.add(callId);
    if (_suppressedDeclineIds.length > 50) {
      _suppressedDeclineIds.remove(_suppressedDeclineIds.first);
    }
  }

  static bool consumeSuppressedDecline(String callId) {
    return _suppressedDeclineIds.remove(callId);
  }

  static void suppressNextEnd(String? callId) {
    if (callId == null || callId.isEmpty) return;
    _suppressedEndIds.add(callId);
    if (_suppressedEndIds.length > 50) {
      _suppressedEndIds.remove(_suppressedEndIds.first);
    }
  }

  static bool consumeSuppressedEnd(String callId) {
    return _suppressedEndIds.remove(callId);
  }

  /// Starts the persistent Android ongoing call notification + `phoneCall |
  /// microphone` foreground service for outgoing or in-app-accepted calls so
  /// the user ALWAYS sees their active call status and can hang up even after
  /// closing the full-screen UI or locking the phone.
  static Future<void> startOngoingCallKit({
    required String callId,
    required String roomName,
    required String peerId,
    required String peerName,
    String? peerAvatar,
  }) async {
    if (!isAndroid || callId.isEmpty) return;
    final safeName = peerName.trim().isEmpty ? 'Friend' : peerName.trim();
    final trimmedAvatar = peerAvatar?.trim();
    final safeAvatar =
        (trimmedAvatar != null && trimmedAvatar.startsWith('https://'))
            ? trimmedAvatar
            : null;
    try {
      if (await isCallActiveInCallKit(callId, roomName: roomName)) return;
      await FlutterCallkitIncoming.startCall(
        CallKitParams(
          id: callId,
          nameCaller: safeName,
          appName: 'PageClock',
          avatar: safeAvatar,
          handle: 'PageClock Audio',
          type: 0,
          callingNotification: const NotificationParams(
            showNotification: true,
            isShowCallback: false,
            subtitle: 'Ongoing audio call',
          ),
          extra: <String, dynamic>{
            'callId': callId,
            'roomName': roomName,
            'callerId': peerId,
            'callerName': safeName,
            'callerAvatar': safeAvatar ?? '',
          },
          android: const AndroidParams(
            isCustomNotification: false,
            isShowLogo: false,
            isShowCallID: true,
            isShowFullLockedScreen: true,
            isFullScreen: false,
            isImportant: true,
            backgroundColor: '#0C1017',
            actionColor: '#22C55E',
            textColor: '#FFFFFF',
          ),
        ),
      );
    } catch (e) {
      debugPrint('[CallService] startOngoingCallKit failed: $e');
    }
  }

  static Future<void> setCallConnected(String? callId) async {
    if (!isAndroid || callId == null || callId.isEmpty) return;
    try {
      await FlutterCallkitIncoming.setCallConnected(callId);
    } catch (_) {}
  }

  static Future<void> dismissCallKit(
    String? callId, {
    bool suppressDeclineEvent = true,
    bool suppressEndEvent = false,
    String? roomName,
  }) async {
    if (!isAndroid) return;
    if (suppressDeclineEvent) {
      suppressNextDecline(callId);
    }
    if (suppressEndEvent) {
      suppressNextEnd(callId);
    }
    try {
      await hideCallKitPopup(callId, roomName: roomName);
      if (callId != null && callId.isNotEmpty) {
        await FlutterCallkitIncoming.endCall(callId);
      } else if (roomName != null && roomName.isNotEmpty) {
        final calls = await FlutterCallkitIncoming.activeCalls();
        for (final call in calls) {
          final extra = call.extra;
          if (extra != null && (extra['roomName'] as String?) == roomName) {
            if (suppressDeclineEvent) suppressNextDecline(call.id);
            if (suppressEndEvent) suppressNextEnd(call.id);
            await FlutterCallkitIncoming.endCall(call.id);
          }
        }
      }
    } catch (_) {}
  }

  static Future<bool> canUseFullScreenIntent() async {
    if (!isAndroid) return true;
    try {
      return await FlutterCallkitIncoming.canUseFullScreenIntent();
    } catch (_) {
      return true;
    }
  }

  static Future<void> requestFullScreenIntent() async {
    if (!isAndroid) return;
    try {
      await FlutterCallkitIncoming.requestFullIntentPermission();
    } catch (_) {}
  }

  static Future<CallJoinPayload> _invokeJoin({
    required Map<String, dynamic> body,
  }) async {
    try {
      final res = await _client.functions
          .invoke('call-token', body: body)
          .timeout(const Duration(seconds: 15));
      final data = res.data;
      if (data is Map) {
        final map = Map<String, dynamic>.from(data);
        final err = map['error'] as String?;
        if (err != null && err.isNotEmpty) {
          throw CallServiceException(err);
        }
        final callId = (map['callId'] as String?) ?? '';
        final roomName = map['roomName'] as String?;
        final expiresAt = (map['expiresAt'] as num?)?.toInt() ??
            (DateTime.now().millisecondsSinceEpoch + 35000);
        final url = map['url'] as String?;
        final token = map['token'] as String?;
        if (roomName != null && url != null && token != null) {
          return CallJoinPayload(
            callId: callId,
            roomName: roomName,
            expiresAt: expiresAt,
            url: url,
            token: token,
          );
        }
      }
      throw const CallServiceException('Could not start audio call.');
    } on CallServiceException {
      rethrow;
    } on FunctionException catch (e) {
      final details = e.details;
      if (details is Map && details['error'] is String) {
        throw CallServiceException(details['error'] as String);
      }
      throw const CallServiceException('Could not connect to calling service.');
    } catch (_) {
      throw const CallServiceException(
        'Could not start audio call. Check your connection.',
      );
    }
  }
}
