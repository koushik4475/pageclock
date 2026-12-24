import 'package:supabase_flutter/supabase_flutter.dart';

class CallSession {
  const CallSession({
    required this.id,
    required this.roomName,
    required this.callerId,
    required this.calleeId,
    required this.status,
    this.createdAt,
    this.answeredAt,
    this.endedAt,
  });

  final String id;
  final String roomName;
  final String callerId;
  final String calleeId;
  final String status;
  final DateTime? createdAt;
  final DateTime? answeredAt;
  final DateTime? endedAt;

  bool get isRinging => status == 'ringing';
  bool get isActive => status == 'active';
  bool get isTerminal =>
      status == 'ended' ||
      status == 'declined' ||
      status == 'missed' ||
      status == 'cancelled';

  factory CallSession.fromJson(Map<String, dynamic> json) {
    return CallSession(
      id: json['id'] as String,
      roomName: json['room_name'] as String,
      callerId: json['caller_id'] as String,
      calleeId: json['callee_id'] as String,
      status: (json['status'] as String?) ?? 'ringing',
      createdAt: DateTime.tryParse((json['created_at'] as String?) ?? ''),
      answeredAt: DateTime.tryParse((json['answered_at'] as String?) ?? ''),
      endedAt: DateTime.tryParse((json['ended_at'] as String?) ?? ''),
    );
  }
}

class CallJoinPayload {
  const CallJoinPayload({
    required this.call,
    required this.url,
    required this.token,
  });

  final CallSession call;
  final String url;
  final String token;
}

class CallServiceException implements Exception {
  const CallServiceException(this.message);
  final String message;

  @override
  String toString() => message;
}

class CallService {
  CallService._();

  static SupabaseClient get _client => Supabase.instance.client;

  static Future<CallJoinPayload> startAudioCall(String calleeId) async {
    return _invokeJoin(
      body: {
        'action': 'start',
        'calleeId': calleeId,
        'callType': 'audio',
      },
    );
  }

  static Future<CallJoinPayload> joinCall(String callId) async {
    return _invokeJoin(
      body: {
        'action': 'join',
        'callId': callId,
      },
    );
  }

  static Future<void> endCall(String callId, {String? reason}) async {
    try {
      await _client.functions.invoke(
        'call-token',
        body: {
          'action': 'end',
          'callId': callId,
          if (reason != null) 'reason': reason,
        },
      );
    } catch (_) {
      // Best-effort cleanup; never crash on hangup.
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
        final callMap = map['call'];
        final url = map['url'] as String?;
        final token = map['token'] as String?;
        if (callMap is Map && url != null && token != null) {
          return CallJoinPayload(
            call: CallSession.fromJson(Map<String, dynamic>.from(callMap)),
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
