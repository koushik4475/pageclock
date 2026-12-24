import 'package:supabase_flutter/supabase_flutter.dart';

/// Ephemeral LiveKit join credentials — calls are NEVER stored in the database.
class CallJoinPayload {
  const CallJoinPayload({
    required this.roomName,
    required this.url,
    required this.token,
  });

  final String roomName;
  final String url;
  final String token;
}

class CallServiceException implements Exception {
  const CallServiceException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Ephemeral call signaling using Supabase Realtime Broadcast + Edge Function
/// JWT minting. Zero call records are persisted to Postgres.
class CallService {
  CallService._();

  static SupabaseClient get _client => Supabase.instance.client;

  static String signalChannelName(String userId) => 'call-signal-$userId';

  static Future<CallJoinPayload> startAudioCall({
    required String calleeId,
    required String callerName,
    String? callerAvatarUrl,
  }) async {
    final payload = await _invokeJoin(
      body: {
        'action': 'start',
        'calleeId': calleeId,
      },
    );
    final callerId = _client.auth.currentUser?.id;
    if (callerId != null) {
      await sendSignal(
        targetUserId: calleeId,
        event: 'ring',
        payload: {
          'roomName': payload.roomName,
          'callerId': callerId,
          'callerName': callerName,
          'callerAvatar': callerAvatarUrl ?? '',
        },
      );
    }
    return payload;
  }

  static Future<CallJoinPayload> joinCall({
    required String roomName,
    required String peerId,
  }) async {
    final payload = await _invokeJoin(
      body: {
        'action': 'join',
        'roomName': roomName,
        'peerId': peerId,
      },
    );
    await sendSignal(
      targetUserId: peerId,
      event: 'accept',
      payload: {'roomName': roomName},
    );
    return payload;
  }

  static Future<void> endCall({
    required String peerId,
    required String roomName,
    String reason = 'ended',
  }) async {
    await sendSignal(
      targetUserId: peerId,
      event: 'end',
      payload: {'roomName': roomName, 'reason': reason},
    );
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
      // Best-effort push dismissal; never crash on hangup.
    }
  }

  static Future<void> sendSignal({
    required String targetUserId,
    required String event,
    required Map<String, dynamic> payload,
  }) async {
    final channel = _client.channel(signalChannelName(targetUserId));
    try {
      await channel.sendBroadcastMessage(event: event, payload: payload);
    } catch (_) {
      // Ephemeral best-effort broadcast.
    } finally {
      try {
        await _client.removeChannel(channel);
      } catch (_) {}
    }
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
        final roomName = map['roomName'] as String?;
        final url = map['url'] as String?;
        final token = map['token'] as String?;
        if (roomName != null && url != null && token != null) {
          return CallJoinPayload(
            roomName: roomName,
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
      throw const CallServiceException('Could not start audio call. Check your connection.');
    }
  }
}
