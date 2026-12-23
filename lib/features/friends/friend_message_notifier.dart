import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/completion_sound_service.dart';
import '../../core/services/notification_service.dart';
import '../../core/services/push_token_service.dart';

/// Listens for incoming friend chat messages and raises a privacy-safe alert
/// ("You have a message from <friend>") with a calm chime. Never displays the
/// message body in notifications.
class FriendMessageNotifier extends StatefulWidget {
  final Widget child;
  const FriendMessageNotifier({super.key, required this.child});

  @override
  State<FriendMessageNotifier> createState() => _FriendMessageNotifierState();
}

class _FriendMessageNotifierState extends State<FriendMessageNotifier> {
  RealtimeChannel? _channel;
  String? _userId;
  final Set<String> _seenIds = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSubscription();
  }

  void _syncSubscription() {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == _userId) return;
    _unsubscribe();
    _userId = uid;
    if (uid == null) return;

    PushTokenService.initializeAndSync();

    _channel = Supabase.instance.client
        .channel('friend-msg-alerts-$uid')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'friend_chat_messages',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'recipient',
            value: uid,
          ),
          callback: (payload) => _onIncoming(payload.newRecord),
        )
        .subscribe();
  }

  Future<void> _onIncoming(Map<String, dynamic> record) async {
    final id = record['id'] as String?;
    final sender = record['sender'] as String?;
    if (id == null || sender == null || !_seenIds.add(id)) return;

    var friendName = 'a friend';
    try {
      final row = await Supabase.instance.client
          .from('friend_profiles')
          .select('display_name')
          .eq('user_id', sender)
          .maybeSingle();
      final fetched = (row?['display_name'] as String?)?.trim();
      if (fetched != null && fetched.isNotEmpty) friendName = fetched;
    } catch (_) {}

    await CompletionSoundService.playCalmChime();
    await NotificationService.showFriendMessageAlert(friendName: friendName);

    if (kIsWeb && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('You have a message from $friendName'),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  void _unsubscribe() {
    final ch = _channel;
    _channel = null;
    if (ch != null) {
      Supabase.instance.client.removeChannel(ch);
    }
  }

  @override
  void dispose() {
    _unsubscribe();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
