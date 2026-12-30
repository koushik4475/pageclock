import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../features/calls/call_service.dart';

/// Top-level background FCM handler — registered early inside `main()`.
/// Handles data-only high-priority call pushes even when PageClock is
/// backgrounded, locked, or completely killed.
@pragma('vm:entry-point')
Future<void> firebaseBackgroundMessageHandler(RemoteMessage message) async {
  try {
    WidgetsFlutterBinding.ensureInitialized();
  } catch (_) {}
  try {
    await Firebase.initializeApp();
  } catch (e) {
    debugPrint('[PushTokenService] bg Firebase init warning: $e');
  }

  final data = message.data;
  final type = data['type'] as String?;
  if (type == 'incoming_call') {
    final callId = (data['call_id'] as String?) ?? '';
    final roomName = (data['room_name'] as String?) ?? '';
    final callerId = (data['caller_id'] as String?) ?? '';
    final callerName = (data['caller_name'] as String?) ?? 'Friend';
    final callerAvatar = data['caller_avatar'] as String?;
    final expiresAtMs =
        int.tryParse((data['expires_at'] as String?) ?? '') ?? 0;

    if (callId.isEmpty || roomName.isEmpty || callerId.isEmpty) return;
    if (expiresAtMs > 0 &&
        DateTime.now().millisecondsSinceEpoch > expiresAtMs + 2000) {
      return;
    }

    if (await CallService.isCallActiveInCallKit(callId, roomName: roomName)) {
      return;
    }

    await CallService.showCallKitIncoming(
      callId: callId,
      roomName: roomName,
      callerId: callerId,
      callerName: callerName,
      callerAvatar: callerAvatar,
      expiresAtMs: expiresAtMs > 0
          ? expiresAtMs
          : DateTime.now().millisecondsSinceEpoch + 35000,
    );
  } else if (type == 'call_ended' ||
      type == 'cancel_call' ||
      type == 'answered_elsewhere') {
    final callId = data['call_id'] as String?;
    final roomName = data['room_name'] as String?;
    if (callId != null && callId.isNotEmpty) {
      // NEVER kill an active accepted call/ongoing FGS when `answered_elsewhere`
      // bounces back to the accepting device itself!
      if (type == 'answered_elsewhere') {
        try {
          final calls = await FlutterCallkitIncoming.activeCalls();
          final isAcceptedHere = calls.any((c) {
            final matchesId = c.id == callId;
            final matchesRoom = roomName != null &&
                roomName.isNotEmpty &&
                c.extra != null &&
                (c.extra!['roomName'] as String?) == roomName;
            return (matchesId || matchesRoom) && c.isAccepted;
          });
          if (isAcceptedHere) return;
        } catch (_) {
          // Fail safe: never tear down an ongoing call blindly on `answered_elsewhere`.
          return;
        }
      }
      await CallService.dismissCallKit(
        callId,
        suppressDeclineEvent: true,
        suppressEndEvent: true,
        roomName: roomName,
      );
    }
  } else if (type == 'chat_unsend') {
    final senderId = data['sender_id'] as String?;
    if (senderId != null && senderId.isNotEmpty) {
      try {
        await FlutterLocalNotificationsPlugin().cancel(0, tag: 'chat_$senderId');
      } catch (_) {}
    }
  }
}

/// Registers the Android device's FCM token in Supabase (`public.user_push_tokens`)
/// and routes foreground/background call data pushes to CallKit + listeners.
class PushTokenService {
  static bool _earlyRegistered = false;
  static bool _initialized = false;
  static void Function(Map<String, dynamic> data)? _foregroundCallHandler;

  static void setForegroundCallHandler(
    void Function(Map<String, dynamic> data)? handler,
  ) {
    _foregroundCallHandler = handler;
  }

  /// Safe to call directly inside `main()` before `runApp`.
  static Future<void> registerBackgroundHandlerEarly() async {
    if (_earlyRegistered) return;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(firebaseBackgroundMessageHandler);
      _earlyRegistered = true;
    } catch (e) {
      debugPrint('[PushTokenService] Early FCM setup skipped: $e');
    }
  }

  static Future<void> _ensureListenersRegistered() async {
    if (_initialized) return;
    _initialized = true; // Set synchronously before any await to avoid duplicates.
    try {
      FirebaseMessaging.instance.onTokenRefresh.listen((token) {
        _uploadToken(token);
      });
      FirebaseMessaging.onMessage.listen((message) {
        final type = message.data['type'] as String?;
        if (type == 'incoming_call' ||
            type == 'call_ended' ||
            type == 'cancel_call' ||
            type == 'answered_elsewhere') {
          _foregroundCallHandler?.call(
            Map<String, dynamic>.from(message.data),
          );
        } else if (type == 'chat_unsend') {
          final senderId = message.data['sender_id'] as String?;
          if (senderId != null && senderId.isNotEmpty) {
            FlutterLocalNotificationsPlugin()
                .cancel(0, tag: 'chat_$senderId')
                .catchError((_) {});
          }
        }
      });
      FirebaseMessaging.onMessageOpenedApp.listen((message) {
        final type = message.data['type'] as String?;
        if (type == 'incoming_call') {
          _foregroundCallHandler?.call(
            Map<String, dynamic>.from(message.data),
          );
        }
      });
      final initial = await FirebaseMessaging.instance.getInitialMessage();
      if (initial != null && initial.data['type'] == 'incoming_call') {
        _foregroundCallHandler?.call(
          Map<String, dynamic>.from(initial.data),
        );
      }
    } catch (e) {
      _initialized = false;
      debugPrint('[PushTokenService] Listener setup warning: $e');
    }
  }

  /// Always syncs the device FCM token when signed in so incoming calls work
  /// even before the user visits Settings to toggle message notifications.
  static Future<void> syncCallPushToken() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      if (!_earlyRegistered) {
        await registerBackgroundHandlerEarly();
      }
      await _ensureListenersRegistered();
      final client = Supabase.instance.client;
      if (client.auth.currentUser == null) return;
      final token = await FirebaseMessaging.instance.getToken();
      if (token != null && token.isNotEmpty) {
        await _uploadToken(token);
      }
    } catch (e) {
      debugPrint('[PushTokenService] Call token sync skipped: $e');
    }
  }

  static Future<void> initializeAndSync({
    bool notificationsEnabled = true,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      if (!_earlyRegistered) {
        await registerBackgroundHandlerEarly();
      }
      await _ensureListenersRegistered();

      if (!notificationsEnabled) return;

      await FirebaseMessaging.instance.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      final token = await FirebaseMessaging.instance.getToken();
      if (token != null && token.isNotEmpty) {
        await _uploadToken(token);
      }
    } catch (e) {
      debugPrint('[PushTokenService] FCM init skipped: $e');
    }
  }

  static Future<void> unregisterCurrentToken() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final client = Supabase.instance.client;
      if (client.auth.currentUser == null) return;
      final token = await FirebaseMessaging.instance.getToken();
      if (token == null || token.isEmpty) return;
      await client.from('user_push_tokens').delete().eq('token', token);
    } catch (_) {}
  }

  static Future<void> _uploadToken(String token) async {
    try {
      final client = Supabase.instance.client;
      if (client.auth.currentUser == null) return;
      await client.rpc('upsert_push_token', params: {
        'p_token': token,
        'p_platform': 'android',
      });
    } catch (e) {
      debugPrint('[PushTokenService] Token upload failed: $e');
    }
  }
}
