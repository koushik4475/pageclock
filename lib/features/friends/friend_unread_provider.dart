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

  int _refreshSeq = 0;
  final Map<String, int> _arrivalEpoch = {};
  final Map<String, int> _markReadEpoch = {};
  final Map<String, int> _markReadInFlight = {};

  Future<void> refreshFromServer() async {
    final client = Supabase.instance.client;
    final uid = client.auth.currentUser?.id;
    if (uid == null) {
      reset();
      return;
    }

    final seq = ++_refreshSeq;
    final arrivalsBefore = Map<String, int>.from(_arrivalEpoch);
    final markReadBefore = Map<String, int>.from(_markReadEpoch);

    Map<String, int>? serverUnread;
    try {
      final rows = await client.rpc('friend_chat_unread_counts');
      if (!mounted || seq != _refreshSeq || client.auth.currentUser?.id != uid) {
        return;
      }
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
        serverUnread = fresh;
      }
    } catch (_) {
      // Migration 0016 may not be applied yet; keep existing in-memory counts.
      if (!mounted || seq != _refreshSeq || client.auth.currentUser?.id != uid) {
        return;
      }
    }

    int? incoming;
    try {
      final rows = await client.rpc('friend_requests_view');
      if (!mounted || seq != _refreshSeq || client.auth.currentUser?.id != uid) {
        return;
      }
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
        if (!mounted ||
            seq != _refreshSeq ||
            client.auth.currentUser?.id != uid) {
          return;
        }
        incoming = (rows as List)
            .where((r) => r is Map && r['requester'] != uid)
            .length;
      } catch (_) {}
    }

    if (!mounted || seq != _refreshSeq || client.auth.currentUser?.id != uid) {
      return;
    }

    Map<String, int> nextUnread = state.unreadByFriend;
    if (serverUnread != null) {
      final allKeys = <String>{
        ...serverUnread.keys,
        ...state.unreadByFriend.keys,
        ..._arrivalEpoch.keys,
        ..._markReadInFlight.keys,
        ..._markReadEpoch.keys,
      };
      final merged = <String, int>{};
      for (final fid in allKeys) {
        if (fid == state.activeFriendId) continue;
        final markedInFlight = _markReadInFlight.containsKey(fid);
        final markedDuringRefresh =
            (_markReadEpoch[fid] ?? 0) != (markReadBefore[fid] ?? 0);
        if (markedInFlight || markedDuringRefresh) {
          // Keep recently marked-read threads at 0 unless a new message arrived
          // after markRead started while the user is not viewing that thread.
          final postMarkArrivals = _arrivalEpoch[fid] ?? 0;
          if (postMarkArrivals > 0) {
            merged[fid] = postMarkArrivals;
          }
          continue;
        }
        final serverVal = serverUnread[fid] ?? 0;
        final arrivalDelta =
            (_arrivalEpoch[fid] ?? 0) - (arrivalsBefore[fid] ?? 0);
        if (arrivalDelta > 0) {
          final currentVal = state.unreadByFriend[fid] ?? 0;
          final v = currentVal > serverVal ? currentVal : serverVal;
          if (v > 0) merged[fid] = v;
        } else if (serverVal > 0) {
          merged[fid] = serverVal;
        }
      }
      nextUnread = merged;
    }

    state = state.copyWith(
      unreadByFriend: nextUnread,
      incomingPendingRequests: incoming ?? state.incomingPendingRequests,
    );
  }

  void incrementFrom(String senderId) {
    if (senderId == state.activeFriendId) {
      markRead(senderId);
      return;
    }
    _arrivalEpoch[senderId] = (_arrivalEpoch[senderId] ?? 0) + 1;
    final next = Map<String, int>.from(state.unreadByFriend);
    next[senderId] = (next[senderId] ?? 0) + 1;
    state = state.copyWith(unreadByFriend: next);
  }

  void setActiveFriend(String? friendId) {
    if (friendId == null) {
      state = state.copyWith(clearActiveFriend: true);
      return;
    }
    _arrivalEpoch.remove(friendId);
    final next = Map<String, int>.from(state.unreadByFriend);
    next.remove(friendId);
    state = state.copyWith(unreadByFriend: next, activeFriendId: friendId);
  }

  void clearActiveFriendIf(String friendId) {
    if (state.activeFriendId == friendId) {
      state = state.copyWith(clearActiveFriend: true);
    }
  }

  void clearFriend(String friendId) {
    _arrivalEpoch.remove(friendId);
    _markReadEpoch.remove(friendId);
    _markReadInFlight.remove(friendId);
    if (state.unreadByFriend.containsKey(friendId) ||
        state.activeFriendId == friendId) {
      final next = Map<String, int>.from(state.unreadByFriend)
        ..remove(friendId);
      state = state.copyWith(
        unreadByFriend: next,
        clearActiveFriend: state.activeFriendId == friendId,
      );
    }
  }

  Future<void> markRead(String friendId) async {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    _markReadEpoch[friendId] = (_markReadEpoch[friendId] ?? 0) + 1;
    _arrivalEpoch.remove(friendId);
    if (state.unreadByFriend.containsKey(friendId)) {
      final next = Map<String, int>.from(state.unreadByFriend);
      next.remove(friendId);
      state = state.copyWith(unreadByFriend: next);
    }
    if (uid == null) return;
    _markReadInFlight[friendId] = (_markReadInFlight[friendId] ?? 0) + 1;
    try {
      await Supabase.instance.client.rpc(
        'friend_chat_mark_read',
        params: {'other': friendId},
      );
    } catch (_) {
      // Safe no-op before migration 0016 is applied.
    } finally {
      final remaining = (_markReadInFlight[friendId] ?? 1) - 1;
      if (remaining <= 0) {
        _markReadInFlight.remove(friendId);
      } else {
        _markReadInFlight[friendId] = remaining;
      }
    }
  }

  void reset() {
    _refreshSeq++;
    _arrivalEpoch.clear();
    _markReadEpoch.clear();
    _markReadInFlight.clear();
    state = const FriendUnreadState();
  }
}

final friendUnreadProvider =
    StateNotifierProvider<FriendUnreadNotifier, FriendUnreadState>(
  (ref) => FriendUnreadNotifier(),
);
