import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class FriendUnreadState {
  const FriendUnreadState({
    this.unreadByFriend = const {},
    this.incomingPendingRequests = 0,
    this.activeFriendId,
  });

  final Map<String, int> unreadByFriend;
  final int incomingPendingRequests;
  final String? activeFriendId;

  int get totalUnreadMessages =>
      unreadByFriend.values.fold<int>(0, (sum, n) => sum + n);

  int get totalBadgeCount => totalUnreadMessages + incomingPendingRequests;

  int unreadFor(String friendId) => unreadByFriend[friendId] ?? 0;

  FriendUnreadState copyWith({
    Map<String, int>? unreadByFriend,
    int? incomingPendingRequests,
    String? activeFriendId,
    bool clearActiveFriend = false,
  }) {
    return FriendUnreadState(
      unreadByFriend: unreadByFriend ?? this.unreadByFriend,
      incomingPendingRequests:
          incomingPendingRequests ?? this.incomingPendingRequests,
      activeFriendId:
          clearActiveFriend ? null : (activeFriendId ?? this.activeFriendId),
    );
  }
}

class FriendUnreadNotifier extends StateNotifier<FriendUnreadState> {
  FriendUnreadNotifier() : super(const FriendUnreadState());

  Future<void> refreshFromServer() async {
    final client = Supabase.instance.client;
    final uid = client.auth.currentUser?.id;
    if (uid == null) {
      state = const FriendUnreadState();
      return;
    }

    final nextUnread = Map<String, int>.from(state.unreadByFriend);
    var gotUnread = false;
    try {
      final rows = await client.rpc('friend_chat_unread_counts');
      if (rows is List) {
        final fresh = <String, int>{};
        for (final raw in rows) {
          if (raw is Map) {
            final fid = raw['friend_id'] as String?;
            final cnt = (raw['unread_count'] as num?)?.toInt() ?? 0;
            if (fid != null && cnt > 0) {
              fresh[fid] = cnt;
            }
          }
        }
        // Keep active open thread cleared if user is viewing it right now.
        if (state.activeFriendId != null) {
          fresh.remove(state.activeFriendId);
        }
        nextUnread
          ..clear()
          ..addAll(fresh);
        gotUnread = true;
      }
    } catch (_) {
      // Migration 0016 may not be applied yet; keep existing in-memory counts.
    }

    int incoming = state.incomingPendingRequests;
    try {
      final rows = await client.rpc('friend_requests_view');
      if (rows is List) {
        incoming = rows.where((r) {
          if (r is! Map) return false;
          return r['status'] == 'pending' && r['requester'] != uid;
        }).length;
      }
    } catch (_) {
      try {
        final rows = await client
            .from('friend_links')
            .select('requester,status')
            .or('user_a.eq.$uid,user_b.eq.$uid')
            .eq('status', 'pending');
        incoming = (rows as List)
            .where((r) => r is Map && r['requester'] != uid)
            .length;
      } catch (_) {}
    }

    if (!mounted) return;
    state = state.copyWith(
      unreadByFriend: gotUnread ? nextUnread : state.unreadByFriend,
      incomingPendingRequests: incoming,
    );
  }

  void incrementFrom(String senderId) {
    if (senderId == state.activeFriendId) {
      markRead(senderId);
      return;
    }
    final next = Map<String, int>.from(state.unreadByFriend);
    next[senderId] = (next[senderId] ?? 0) + 1;
    state = state.copyWith(unreadByFriend: next);
  }

  void setActiveFriend(String? friendId) {
    if (friendId == null) {
      state = state.copyWith(clearActiveFriend: true);
      return;
    }
    final next = Map<String, int>.from(state.unreadByFriend);
    next.remove(friendId);
    state = state.copyWith(unreadByFriend: next, activeFriendId: friendId);
  }

  Future<void> markRead(String friendId) async {
    if (state.unreadByFriend.containsKey(friendId)) {
      final next = Map<String, int>.from(state.unreadByFriend);
      next.remove(friendId);
      state = state.copyWith(unreadByFriend: next);
    }
    try {
      await Supabase.instance.client.rpc(
        'friend_chat_mark_read',
        params: {'other': friendId},
      );
    } catch (_) {
      // Safe no-op before migration 0016 is applied.
    }
  }

  void reset() {
    state = const FriendUnreadState();
  }
}

final friendUnreadProvider =
    StateNotifierProvider<FriendUnreadNotifier, FriendUnreadState>(
  (ref) => FriendUnreadNotifier(),
);
