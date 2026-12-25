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

/// Ephemeral in-memory active call snapshot for busy/glare guards and the
/// minimized floating call bar.
class ActiveCallSnapshot {
  const ActiveCallSnapshot({
    required this.callId,
    required this.roomName,
    required this.peerId,
    required this.peerName,
    this.peerAvatarUrl,
    this.isIncoming = false,
  });

  final String callId;
  final String roomName;
  final String peerId;
  final String peerName;
  final String? peerAvatarUrl;
  final bool isIncoming;
}

/// Coordinates ephemeral LiveKit calls via the hardened `call-token` Edge
/// Function (server-side HMAC room signing + private Broadcast relay +
/// data-only FCM wake-up) and native Android `flutter_callkit_incoming`.
///
/// ZERO call records are stored in Postgres.
class CallService {
  CallService._();

  static SupabaseClient get _client => Supabase.instance.client;

  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static String signalChannelName(String userId) => 'call-signal-$userId';

  static final ValueNotifier<ActiveCallSnapshot?> activeCall =
      ValueNotifier<ActiveCallSnapshot?>(null);
  static final ValueNotifier<bool> isCallMinimized = ValueNotifier<bool>(false);
  static final ValueNotifier<bool> isCallScreenVisible =
      ValueNotifier<bool>(false);

  static VoidCallback? _restoreCallback;
  static VoidCallback? _hangUpFromMiniBarCallback;

  static void registerActiveCallCallbacks({
    VoidCallback? onRestore,
    VoidCallback? onHangUp,
  }) {
    _restoreCallback = onRestore;
    _hangUpFromMiniBarCallback = onHangUp;
  }

  static void restoreMinimizedCall() => _restoreCallback?.call();
  static void hangUpMinimizedCall() => _hangUpFromMiniBarCallback?.call();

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
      await _client.functions.invoke(
        'call-token',
        body: {
          'action': 'end',
          'peerId': peerId,
          'roomName': roomName,
          'reason': reason,
        },
      );
    } catch (_) {
      // Best-effort server relay + push dismissal; never crash on hangup.
    }
  }

  static Future<void> showCallKitIncoming({
    required String callId,
    required String roomName,
    required String callerId,
    required String callerName,
    String? callerAvatar,
    required int expiresAtMs,
  }) async {
    if (!isAndroid) return;
    final remainingMs = expiresAtMs - DateTime.now().millisecondsSinceEpoch;
    if (remainingMs <= 1500) return;

    final safeName = callerName.trim().isEmpty ? 'Friend' : callerName.trim();
    final safeAvatar =
        (callerAvatar != null && callerAvatar.startsWith('https://'))
            ? callerAvatar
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
          isShowCallID: false,
          isShowFullLockedScreen: true,
          isFullScreen: true,
          isImportant: true,
          ringtonePath: 'calm',
          backgroundColor: '#11161F',
          actionColor: '#22C55E',
          textColor: '#FFFFFF',
          textAccept: 'Accept',
          textDecline: 'Decline',
          incomingCallNotificationChannelName: 'Incoming audio calls',
          missedCallNotificationChannelName: 'Missed calls',
        ),
      ),
    );
  }

  static Future<void> dismissCallKit(String? callId) async {
    if (!isAndroid) return;
    try {
      if (callId != null && callId.isNotEmpty) {
        await FlutterCallkitIncoming.endCall(callId);
      } else {
        await FlutterCallkitIncoming.endAllCalls();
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
      final res = await _client.functions.invoke('call-token', body: body);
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
