import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

@pragma('vm:entry-point')
Future<void> firebaseBackgroundMessageHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
  } catch (_) {}
}

/// Registers the Android device's FCM token in Supabase (`public.user_push_tokens`)
/// so `send-friend-push` can deliver privacy-safe background notifications
/// ("You have a message from <Friend Name>") even when PageClock is closed.
class PushTokenService {
  static bool _initialized = false;

  static Future<void> initializeAndSync({bool notificationsEnabled = true}) async {
    if (!notificationsEnabled) return;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      if (!_initialized) {
        await Firebase.initializeApp();
        FirebaseMessaging.onBackgroundMessage(firebaseBackgroundMessageHandler);
        FirebaseMessaging.instance.onTokenRefresh.listen((token) {
          _uploadToken(token);
        });
        _initialized = true;
      }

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
      await client
          .from('user_push_tokens')
          .delete()
          .eq('token', token);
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
