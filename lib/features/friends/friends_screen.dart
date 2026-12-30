import 'dart:async';
import 'dart:math' as math;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../calls/audio_call_screen.dart';
import '../calls/call_service.dart';
import 'chat_theme.dart';
import 'friend_unread_provider.dart';
import 'friends_workspace.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const Duration _kOnlineThreshold = Duration(seconds: 150);

String _safeAvatarInitials(String name) {
  final parts =
      name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
  if (parts.isEmpty) return '?';
  String firstGraphemeUnit(String s) =>
      String.fromCharCode(s.runes.first).toUpperCase();
  if (parts.length == 1) return firstGraphemeUnit(parts.first);
  return firstGraphemeUnit(parts.first) + firstGraphemeUnit(parts.last);
}

/// Friends are opt-in. Users can search by exact Client ID or (when enabled) display name.
class FriendsScreen extends ConsumerStatefulWidget {
  const FriendsScreen({super.key});
  @override
  ConsumerState<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends ConsumerState<FriendsScreen> {
  final client = Supabase.instance.client;
  final search = TextEditingController();
  Map<String, dynamic>? self;
  List<Map<String, dynamic>> searchResults = [];
  bool searching = false;
  String? searchError;
  String? searchEmptyMessage;
  Timer? _searchDebounce;
  int _searchSeq = 0;
  List<Map<String, dynamic>> links = [];
  List<Map<String, dynamic>> requestRows = [];
  bool requestsFromRpc = false;
  Map<String, Map<String, dynamic>> profiles = {};
  bool busy = true;
  bool _refreshing = false;
  bool _reloadQueued = false;
  bool showOnline = true;
  bool discoverableByName = true;
  bool _savingShowOnline = false;
  bool _savingDiscoverable = false;
  int _showOnlineSeq = 0;
  int _discoverableSeq = 0;
  final Set<String> _pendingActionIds = {};
  final Set<String> hiddenPresence = {};
  String? error;
  Timer? heartbeat;
  bool loading = false;
  String? activeFriend;
  int _activeTab = 0; // 0 = Friends, 1 = Requests, 2 = Privacy
  bool showFocus = false;
  bool showAchievements = false;
  final focusInput = TextEditingController();
  bool focusLoaded = false;
  bool avatarSynced = false;

  @override
  void initState() {
    super.initState();
    _load();
    heartbeat = Timer.periodic(const Duration(seconds: 45), (_) => _load());
  }

  FriendUnreadNotifier? _unreadNotifier() {
    if (!mounted) return null;
    try {
      return ref.read(friendUnreadProvider.notifier);
    } catch (_) {
      return null;
    }
  }

  Future<void> _pulse({bool rethrowOnError = false}) async {
    if (client.auth.currentUser == null) return;
    try {
      await client.rpc('friend_heartbeat', params: {'visible': showOnline});
    } catch (_) {
      if (rethrowOnError) rethrow;
      /* offline */
    }
  }

  Future<void> _setShowOnline(bool value) async {
    final prev = showOnline;
    final seq = ++_showOnlineSeq;
    setState(() {
      showOnline = value;
      _savingShowOnline = true;
    });
    try {
      await _pulse(rethrowOnError: true);
    } catch (_) {
      if (!mounted || seq != _showOnlineSeq) return;
      setState(() => showOnline = prev);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update activity status')),
      );
    } finally {
      if (seq == _showOnlineSeq) {
        _savingShowOnline = false;
      }
    }
  }

  Future<void> _load() async {
    if (client.auth.currentUser == null) {
      if (mounted) {
        setState(() {
          busy = false;
          _refreshing = false;
          error = 'Sign in to use Friends.';
        });
      }
      return;
    }
    if (loading) {
      _reloadQueued = true;
      return;
    }
    loading = true;
    if (mounted && !busy) {
      setState(() => _refreshing = true);
    }
    try {
      final me = Map<String, dynamic>.from(await client.rpc('friend_self') as Map);
      if (!_savingShowOnline) showOnline = me['show_online'] == true;
      if (!_savingDiscoverable) discoverableByName = me['discoverable_by_name'] != false;
      try {
        final excluded = await client.from('friend_presence_exclusions').select('hidden_from');
        hiddenPresence..clear()..addAll((excluded as List).map((r) => r['hidden_from'] as String));
      } catch (_) { /* Migration not deployed yet. */ }
      await _pulse();
      if (!avatarSynced) {
        avatarSynced = true;
        final meta = client.auth.currentUser?.userMetadata;
        final photo = meta?['picture'] ?? meta?['avatar_url'];
        if (photo is String && Uri.tryParse(photo)?.scheme == 'https') {
          try { await client.rpc('friend_avatar_update',params:{'new_url':photo}); }
          catch (_) { avatarSynced = false; /* Migration may not be deployed. */ }
        }
      }
      if (!focusLoaded) {
        try {
          final prefs = await client.rpc('friend_focus_view', params: {'other': me['user_id']});
          if (prefs is List && prefs.isNotEmpty) {
            final p = Map<String, dynamic>.from(prefs.first as Map);
            focusInput.text = p['focus_label'] as String? ?? '';
            showAchievements = p['show_achievements'] == true;
          }
          final mine = await client.from('friend_focus_settings').select('show_focus').eq('user_id', me['user_id']).maybeSingle();
          showFocus = mine?['show_focus'] == true;
          focusLoaded = true;
        } catch (_) { /* Settings require migration 0008; do not overwrite. */ }
      }
      final rows = await client.from('friend_links').select('user_a,user_b,requester,status,updated_at').order('updated_at', ascending: false);
      final relations = (rows as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      List<Map<String, dynamic>> loadedRequests = [];
      bool gotRequestsFromRpc = false;
      try {
        final rpcRows = await client.rpc('friend_requests_view');
        if (rpcRows is List) {
          loadedRequests = rpcRows.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          gotRequestsFromRpc = true;
        }
      } catch (_) {
        // Fallback to pending rows from friend_links if migration is not deployed yet.
      }
      final otherIds = relations.where((r) => r['status'] == 'accepted').map((r) =>
        r['user_a'] == me['user_id'] ? r['user_b'] as String : r['user_a'] as String).toList();
      final people = <String, Map<String, dynamic>>{};
      if (otherIds.isNotEmpty) {
        final result = await client.from('friend_profiles').select('user_id,friend_code,display_name,avatar_url').inFilter('user_id',otherIds);
        for (final item in result as List) {
          final p = Map<String, dynamic>.from(item as Map);
          try {
            final presence = await client.rpc('friend_presence_view',params:{'other':p['user_id']});
            if (presence is List && presence.isNotEmpty) p.addAll(Map<String,dynamic>.from(presence.first as Map));
          } catch (_) { /* Private by default when unavailable. */ }
          people[p['user_id'] as String] = p;
        }
      }
      if (mounted) setState(() { self = me; links = relations; requestRows = loadedRequests; requestsFromRpc = gotRequestsFromRpc; profiles = people; if (!otherIds.contains(activeFriend)) activeFriend = null; busy = false; error = null; });
    } catch (e) {
      if (mounted) setState(() { busy = false; error = 'Friends could not load. Check your connection and retry.'; });
    } finally {
      loading = false;
      if (mounted && _refreshing) {
        setState(() => _refreshing = false);
      }
      if (_reloadQueued && mounted) {
        _reloadQueued = false;
        _load();
      }
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    final q = value.trim();
    if (q.isEmpty) {
      setState(() {
        _searchSeq++;
        searching = false;
        searchResults = [];
        searchError = null;
        searchEmptyMessage = null;
      });
      return;
    }
    _searchSeq++;
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (mounted) _search();
    });
  }

  Future<void> _search() async {
    _searchDebounce?.cancel();
    final raw = search.text.trim();
    final upper = raw.toUpperCase();
    final isCode = RegExp(r'^PC-[A-Z2-9]{8}$').hasMatch(upper);
    final seq = ++_searchSeq;

    if (raw.isEmpty) {
      setState(() {
        searching = false;
        searchResults = [];
        searchError = null;
        searchEmptyMessage = null;
      });
      return;
    }
    if (!isCode && raw.length < 2) {
      setState(() {
        searching = false;
        searchResults = [];
        searchError = 'Enter at least 2 characters or a Client ID like PC-ABCD2345.';
        searchEmptyMessage = null;
      });
      return;
    }

    setState(() {
      searching = true;
      searchError = null;
      searchEmptyMessage = null;
    });

    try {
      final result = await client.rpc('friend_search', params: {'query': raw});
      if (!mounted || seq != _searchSeq) return;
      final matches = (result as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        searching = false;
        searchResults = matches;
        searchError = null;
        searchEmptyMessage = matches.isEmpty
            ? 'No matching readers found.'
            : null;
      });
    } catch (_) {
      // Graceful fallback to exact-code lookup if friend_search migration isn't deployed yet.
      if (!isCode) {
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          searching = false;
          searchResults = [];
          searchError = 'Enter a Client ID like PC-ABCD2345.';
          searchEmptyMessage = null;
        });
        return;
      }
      try {
        final fallback = await client.rpc('friend_find', params: {'code': upper});
        if (!mounted || seq != _searchSeq) return;
        final matches = (fallback as List? ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        setState(() {
          searching = false;
          searchResults = matches;
          searchError = null;
          searchEmptyMessage = matches.isEmpty
              ? 'No account found with that Client ID.'
              : null;
        });
      } catch (_) {
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          searching = false;
          searchResults = [];
          searchError = 'Search failed. Try again.';
          searchEmptyMessage = null;
        });
      }
    }
  }

  Future<void> _requestByCode(String code) async {
    final key = 'add:$code';
    if (!_pendingActionIds.add(key)) return;
    if (mounted) setState(() {});
    try {
      await client.rpc('friend_request', params: {'code': code});
      if (!mounted) return;
      final myId = self?['user_id'] as String?;
      setState(() {
        searchResults = searchResults.map((row) {
          if (row['friend_code'] == code) {
            return {
              ...row,
              'relation_status': 'pending',
              'requester': myId,
            };
          }
          return row;
        }).toList();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Friend request sent.')),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        final raw =
            (e is PostgrestException ? e.message : e.toString()).toLowerCase();
        String msg;
        if (raw.contains('self') || raw.contains('yourself')) {
          msg = 'You cannot send a friend request to yourself.';
        } else if (raw.contains('block')) {
          msg = 'Unable to send a request to this reader.';
        } else if (raw.contains('declin')) {
          msg = 'This friend request was previously declined.';
        } else if (raw.contains('already') ||
            raw.contains('duplicate') ||
            raw.contains('unique')) {
          msg = 'A friend request or connection already exists.';
        } else if (raw.contains('not found') || raw.contains('no user')) {
          msg = 'No account found with that Client ID.';
        } else {
          msg =
              'Could not send friend request. Check your connection and try again.';
        }
        setState(() => searchError = msg);
      }
    } finally {
      _pendingActionIds.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _setDiscoverableByName(bool value) async {
    final prev = discoverableByName;
    final seq = ++_discoverableSeq;
    setState(() {
      discoverableByName = value;
      _savingDiscoverable = true;
    });
    try {
      await client.rpc('friend_discoverability_update', params: {'discoverable': value});
    } catch (_) {
      if (!mounted || seq != _discoverableSeq) return;
      setState(() => discoverableByName = prev);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update discoverability setting')),
      );
    } finally {
      if (seq == _discoverableSeq) {
        _savingDiscoverable = false;
      }
    }
  }

  Future<bool> _respond(String other, bool accept) async {
    final key = 'resp:$other';
    if (!_pendingActionIds.add(key)) return false;
    if (mounted) setState(() {});
    try {
      await client.rpc('friend_respond', params: {'other': other, 'accept': accept});
      _unreadNotifier()?.refreshFromServer();
      await _load();
      return true;
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Could not update the request.');
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Could not update the request.'),
          ),
        );
      }
      return false;
    } finally {
      _pendingActionIds.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _removeFriend(String other) async {
    final key = 'remove:$other';
    if (_pendingActionIds.contains(key)) return;
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        backgroundColor: cs.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: cs.outlineVariant),
        ),
        title: const Text('Remove friend?'),
        content: const Text('You will no longer be able to message each other.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (!_pendingActionIds.add(key)) return;
    if (mounted) setState(() {});
    try {
      await client.rpc('friend_remove', params: {'other': other});
      _unreadNotifier()?.clearFriend(other);
      _unreadNotifier()?.refreshFromServer();
      await _load();
    } catch (_) {
      if (mounted) setState(() => error = 'Could not remove friend.');
    } finally {
      _pendingActionIds.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _setPresenceForFriend(String other, bool visible) async {
    final key = 'presence:$other';
    final ownerId = self?['user_id'] as String?;
    if (ownerId == null || !_pendingActionIds.add(key)) return;
    if (mounted) setState(() {});
    try {
      if (visible) {
        await client.from('friend_presence_exclusions').delete().eq('owner_id', ownerId).eq('hidden_from', other);
      } else {
        await client.from('friend_presence_exclusions').insert({'owner_id': ownerId, 'hidden_from': other});
      }
      if (mounted) setState(() { if (visible) { hiddenPresence.remove(other); } else { hiddenPresence.add(other); } });
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Could not update friend visibility')));
    } finally {
      _pendingActionIds.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _saveFocus() async {
    if (!focusLoaded) return;
    try {
      await client.rpc('friend_focus_update', params: {
        'new_label': focusInput.text.trim(),
        'visible_focus': showFocus,
        'visible_achievements': showAchievements,
      });
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Profile visibility saved')));
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save profile privacy settings')));
    }
  }

  bool _isOnline(Map<String, dynamic>? p) {
    if (p == null || p['show_online'] != true) return false;
    final last = DateTime.tryParse(p['last_seen_at'] as String? ?? '');
    if (last == null) return false;
    final diff = DateTime.now().toUtc().difference(last.toUtc());
    return !diff.isNegative && diff < _kOnlineThreshold;
  }

  String _avatarInitials(String name) => _safeAvatarInitials(name);

  Color _initialsBg(String name, bool isDark) {
    const palette = [
      Color(0xFF2F81F7),
      Color(0xFF8B5CF6),
      Color(0xFF0EA5E9),
      Color(0xFF10B981),
      Color(0xFFF59E0B),
      Color(0xFFEF4444),
      Color(0xFFEC4899),
      Color(0xFF14B8A6),
    ];
    final hash = name.codeUnits.fold<int>(0, (acc, c) => (acc * 31 + c) & 0x7fffffff);
    return palette[hash % palette.length].withOpacity(isDark ? 0.28 : 0.16);
  }

  Widget _buildAvatar({
    required String? avatarUrl,
    required String name,
    required Color textPrimary,
    required bool isDark,
    double radius = 19,
  }) {
    final hasAvatar = avatarUrl != null && avatarUrl.startsWith('https://');
    final fallback = Text(
      _avatarInitials(name),
      style: TextStyle(fontSize: radius * 0.68, fontWeight: FontWeight.w800, color: textPrimary),
    );
    return CircleAvatar(
      radius: radius,
      backgroundColor: _initialsBg(name, isDark),
      child: hasAvatar
          ? ClipOval(
              child: Image.network(
                avatarUrl,
                width: radius * 2,
                height: radius * 2,
                fit: BoxFit.cover,
                webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                errorBuilder: (_, __, ___) => fallback,
              ),
            )
          : fallback,
    );
  }

  Widget _buildCodeBadge(String code, bool isDark, Color hairline, Color muted) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: isDark ? Colors.white.withOpacity(.05) : Colors.black.withOpacity(.04),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: hairline),
      ),
      child: Text(
        code,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          fontFamily: 'monospace',
          letterSpacing: 0.25,
          color: muted,
        ),
      ),
    );
  }

  String _formatRelativeTime(String? iso) {
    if (iso == null || iso.isEmpty) return '';
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return '';
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.isNegative || diff.inSeconds < 60) return 'Just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final dtDay = DateTime(dt.year, dt.month, dt.day);
    if (dtDay == yesterday) return 'Yesterday';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${months[dt.month - 1]} ${dt.day}';
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    heartbeat?.cancel();
    search.dispose();
    focusInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final myId = self?['user_id'] as String?;
    final myCode = self?['friend_code'] as String?;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final bg = theme.scaffoldBackgroundColor;
    final surface = cs.surfaceContainerLow;
    final hairline = cs.outlineVariant;
    final textPrimary = cs.onSurface;
    final muted = cs.onSurfaceVariant;
    final onlineGreen =
        isDark ? const Color(0xFF3FB950) : const Color(0xFF1A7F37);
    final unreadBadgeColor =
        isDark ? const Color(0xFFEA580C) : const Color(0xFFC2410C);
    final acceptGreen =
        isDark ? const Color(0xFF2EA043) : const Color(0xFF1A7F37);
    final accent = cs.primary;

    final pendingLinks = requestsFromRpc
        ? requestRows
        : links.where((r) => r['status'] == 'pending').toList();
    final incomingCount = pendingLinks.where((r) => r['requester'] != myId).length;
    final unreadState = ref.watch(friendUnreadProvider);
    final acceptedLinks = links.where((r) => r['status'] == 'accepted').toList()
      ..sort((a, b) {
        final idA = a['user_a'] == myId ? a['user_b'] as String : a['user_a'] as String;
        final idB = b['user_a'] == myId ? b['user_b'] as String : b['user_a'] as String;
        final uA = unreadState.unreadFor(idA) > 0 ? 0 : 1;
        final uB = unreadState.unreadFor(idB) > 0 ? 0 : 1;
        if (uA != uB) return uA.compareTo(uB);
        final onA = _isOnline(profiles[idA]) ? 0 : 1;
        final onB = _isOnline(profiles[idB]) ? 0 : 1;
        return onA.compareTo(onB);
      });

    Widget buildSegmentedTabs() {
      final labels = [
        'Friends',
        incomingCount == 0 ? 'Requests' : 'Requests ($incomingCount)',
        'Privacy',
      ];
      return Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: hairline),
        ),
        child: Row(
          children: List.generate(labels.length, (i) {
            final selected = _activeTab == i;
            return Expanded(
              child: GestureDetector(
                onTap: () => setState(() => _activeTab = i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: selected ? cs.surface : Colors.transparent,
                    borderRadius: BorderRadius.circular(9),
                    border: selected ? Border.all(color: hairline) : null,
                  ),
                  child: Text(
                    labels[i],
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? textPrimary : muted,
                      letterSpacing: -0.2,
                    ),
                  ),
                ),
              ),
            );
          }),
        ),
      );
    }

    Widget buildFriendsTab() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Floating search bar
          Container(
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: hairline),
            ),
            padding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
            child: Row(
              children: [
                Icon(Icons.search_rounded, size: 18, color: muted),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: search,
                    textCapitalization: TextCapitalization.none,
                    style: TextStyle(fontSize: 14, color: textPrimary),
                    decoration: InputDecoration(
                      hintText: 'Search by name or Client ID (PC-ABCD2345)',
                      hintStyle: TextStyle(fontSize: 13, color: muted),
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    onChanged: _onSearchChanged,
                    onSubmitted: (_) => _search(),
                  ),
                ),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: search,
                  builder: (context, value, _) {
                    if (value.text.isEmpty || searching) {
                      return const SizedBox.shrink();
                    }
                    return IconButton(
                      tooltip: 'Clear search',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.close_rounded, size: 18, color: muted),
                      onPressed: () {
                        search.clear();
                        _onSearchChanged('');
                      },
                    );
                  },
                ),
                if (searching)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  TextButton(
                    onPressed: _search,
                    style: TextButton.styleFrom(
                      backgroundColor: accent.withValues(alpha: 0.14),
                      foregroundColor: accent,
                      minimumSize: const Size(0, 32),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    child: const Text('Search', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
              ],
            ),
          ),
          if (searchError != null) ...[
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, size: 15, color: cs.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      searchError!,
                      style: TextStyle(fontSize: 12, color: cs.error, fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (searchEmptyMessage != null) ...[
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  Icon(Icons.search_off_rounded, size: 15, color: muted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      searchEmptyMessage!,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (searchResults.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent.withOpacity(.35)),
              ),
              child: Column(
                children: [
                  for (int i = 0; i < searchResults.length; i++) ...[
                    Builder(builder: (_) {
                      final row = searchResults[i];
                      final uid = row['user_id'] as String?;
                      final code = (row['friend_code'] as String? ?? '').trim();
                      final displayName = (row['display_name'] as String? ?? '').trim();
                      final name = displayName.isNotEmpty
                          ? displayName
                          : (code.isNotEmpty ? code : 'PageClock reader');
                      final avatarUrl = row['avatar_url'] as String?;
                      final status = row['relation_status'] as String?;
                      final requester = row['requester'] as String?;
                      Widget trailing;
                      if (status == 'accepted') {
                        trailing = Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: onlineGreen.withOpacity(.14),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'Friends',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: onlineGreen),
                          ),
                        );
                      } else if (status == 'pending' && requester == myId) {
                        trailing = Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: isDark ? Colors.white.withOpacity(.07) : Colors.black.withOpacity(.06),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'Sent',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted),
                          ),
                        );
                      } else if (status == 'pending' && uid != null) {
                        final busyAction = _pendingActionIds.contains('resp:$uid');
                        trailing = FilledButton(
                          onPressed: busyAction
                              ? null
                              : () async {
                                  final ok = await _respond(uid, true);
                                  if (ok && mounted) {
                                    setState(() {
                                      searchResults = searchResults.map((r) {
                                        if (r['user_id'] == uid) {
                                          return {...r, 'relation_status': 'accepted'};
                                        }
                                        return r;
                                      }).toList();
                                    });
                                  }
                                },
                          style: FilledButton.styleFrom(
                            backgroundColor: acceptGreen,
                            foregroundColor: Colors.white,
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: const Text('Accept', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                        );
                      } else if (status == 'declined') {
                        trailing = Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: isDark ? Colors.white.withOpacity(.06) : Colors.black.withOpacity(.05),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'Declined',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted),
                          ),
                        );
                      } else if (status == 'blocked') {
                        trailing = const SizedBox.shrink();
                      } else {
                        final busyAction = _pendingActionIds.contains('add:$code');
                        trailing = FilledButton(
                          onPressed: (code.isEmpty || busyAction) ? null : () => _requestByCode(code),
                          style: FilledButton.styleFrom(
                            backgroundColor: accent,
                            foregroundColor: cs.onPrimary,
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: const Text('Add', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                        );
                      }
                      return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            _buildAvatar(
                              avatarUrl: avatarUrl,
                              name: name,
                              textPrimary: textPrimary,
                              isDark: isDark,
                              radius: 19,
                            ),
                            const SizedBox(width: 11),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: textPrimary),
                                  ),
                                  if (code.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    _buildCodeBadge(code, isDark, hairline, muted),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            trailing,
                          ],
                        ),
                      );
                    }),
                    if (i < searchResults.length - 1) Divider(height: 1, thickness: 1, color: hairline),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            'YOUR FRIENDS · ${acceptedLinks.length}',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.7,
              color: muted,
            ),
          ),
          const SizedBox(height: 8),
          if (acceptedLinks.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: hairline),
              ),
              child: Text(
                'No friends yet. Search by Friend ID above to connect.',
                style: TextStyle(fontSize: 13, color: muted),
              ),
            )
          else
            Container(
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: hairline),
              ),
              child: Column(
                children: [
                  for (int i = 0; i < acceptedLinks.length; i++) ...[
                    Builder(builder: (_) {
                      final r = acceptedLinks[i];
                      final other = r['user_a'] == myId ? r['user_b'] as String : r['user_a'] as String;
                      final p = profiles[other];
                      final name = p?['display_name'] as String? ?? 'PageClock friend';
                      final online = _isOnline(p);
                      final avatarUrl = p?['avatar_url'] as String?;
                      final hasAvatar = avatarUrl != null && avatarUrl.startsWith('https://');
                      final isSelected = activeFriend == other;
                      final isHidden = hiddenPresence.contains(other);
                      return Material(
                        color: isSelected ? accent.withOpacity(.10) : Colors.transparent,
                        borderRadius: BorderRadius.vertical(
                          top: i == 0 ? const Radius.circular(14) : Radius.zero,
                          bottom: i == acceptedLinks.length - 1 ? const Radius.circular(14) : Radius.zero,
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.vertical(
                            top: i == 0 ? const Radius.circular(14) : Radius.zero,
                            bottom: i == acceptedLinks.length - 1 ? const Radius.circular(14) : Radius.zero,
                          ),
                          onTap: () => setState(() => activeFriend = other),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                            child: Row(
                              children: [
                                GestureDetector(
                                  onTap: () => openFriendProfile(context, other),
                                  child: IgnorePointer(
                                    child: Stack(
                                      clipBehavior: Clip.none,
                                      children: [
                                        CircleAvatar(
                                          radius: 19,
                                          backgroundColor: cs.primaryContainer,
                                          child: hasAvatar
                                              ? ClipOval(
                                                  child: Image.network(
                                                    avatarUrl,
                                                    width: 38,
                                                    height: 38,
                                                    fit: BoxFit.cover,
                                                    webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                                                    errorBuilder: (_, __, ___) => Text(
                                                      _avatarInitials(name),
                                                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cs.onPrimaryContainer),
                                                    ),
                                                  ),
                                                )
                                              : Text(
                                                  _avatarInitials(name),
                                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: cs.onPrimaryContainer),
                                                ),
                                        ),
                                        if (online)
                                          Positioned(
                                            right: -1,
                                            bottom: -1,
                                            child: Container(
                                              width: 11,
                                              height: 11,
                                              decoration: BoxDecoration(
                                                color: onlineGreen,
                                                shape: BoxShape.circle,
                                                border: Border.all(color: surface, width: 2),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                          color: textPrimary,
                                          letterSpacing: -0.2,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        online ? 'Online now' : 'Offline',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: online ? onlineGreen : muted,
                                          fontWeight: online ? FontWeight.w600 : FontWeight.w400,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (unreadState.unreadFor(other) > 0)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 4),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
                                      decoration: BoxDecoration(
                                        color: unreadBadgeColor,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        unreadState.unreadFor(other) > 99
                                            ? '99+'
                                            : '${unreadState.unreadFor(other)}',
                                        style: const TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w800,
                                          color: Colors.white,
                                          height: 1.0,
                                        ),
                                      ),
                                    ),
                                  ),
                                PopupMenuButton<String>(
                                  tooltip: 'Friend options',
                                  icon: Icon(Icons.more_vert_rounded, size: 20, color: muted),
                                  onSelected: (action) {
                                    switch (action) {
                                      case 'profile':
                                        openFriendProfile(context, other);
                                        break;
                                      case 'presence':
                                        _setPresenceForFriend(other, isHidden);
                                        break;
                                      case 'remove':
                                        _removeFriend(other);
                                        break;
                                    }
                                  },
                                  itemBuilder: (context) => [
                                    const PopupMenuItem<String>(
                                      value: 'profile',
                                      child: Row(
                                        children: [
                                          Icon(Icons.person_outline_rounded, size: 18),
                                          SizedBox(width: 10),
                                          Text('View profile'),
                                        ],
                                      ),
                                    ),
                                    PopupMenuItem<String>(
                                      value: 'presence',
                                      enabled: !_pendingActionIds.contains('presence:$other'),
                                      child: Row(
                                        children: [
                                          Icon(
                                            isHidden
                                                ? Icons.visibility_outlined
                                                : Icons.visibility_off_outlined,
                                            size: 18,
                                          ),
                                          const SizedBox(width: 10),
                                          Text(isHidden ? 'Show activity' : 'Hide activity'),
                                        ],
                                      ),
                                    ),
                                    const PopupMenuDivider(),
                                    PopupMenuItem<String>(
                                      value: 'remove',
                                      enabled: !_pendingActionIds.contains('remove:$other'),
                                      child: Row(
                                        children: [
                                          Icon(Icons.person_remove_outlined, size: 18, color: cs.error),
                                          const SizedBox(width: 10),
                                          Text('Remove friend', style: TextStyle(color: cs.error)),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                    if (i < acceptedLinks.length - 1) Divider(height: 1, thickness: 1, color: hairline),
                  ],
                ],
              ),
            ),
        ],
      );
    }

    Widget buildRequestsTab() {
      if (pendingLinks.isEmpty) {
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: hairline),
          ),
          child: Column(
            children: [
              Icon(Icons.inbox_outlined, size: 28, color: muted),
              const SizedBox(height: 8),
              Text('No pending requests', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
              const SizedBox(height: 2),
              Text('New friend invitations will appear here.', style: TextStyle(fontSize: 12, color: muted)),
            ],
          ),
        );
      }
      return Container(
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: hairline),
        ),
        child: Column(
          children: [
            for (int i = 0; i < pendingLinks.length; i++) ...[
              Builder(builder: (_) {
                final r = pendingLinks[i];
                final incoming = r['requester'] != myId;
                final other = (r['user_id'] as String?) ??
                    (r['user_a'] == myId ? r['user_b'] as String : r['user_a'] as String);
                final code = (r['friend_code'] as String? ?? '').trim();
                final displayName = (r['display_name'] as String? ?? '').trim();
                final name = displayName.isNotEmpty
                    ? displayName
                    : (code.isNotEmpty ? code : 'PageClock reader');
                final avatarUrl = r['avatar_url'] as String?;
                final timeLabel = _formatRelativeTime(r['updated_at'] as String?);
                final busyAction = _pendingActionIds.contains('resp:$other');
                Widget buildActions() {
                  if (incoming) {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        OutlinedButton(
                          onPressed: busyAction ? null : () => _respond(other, false),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: muted,
                            side: BorderSide(color: hairline),
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: const Text('Decline', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                        ),
                        const SizedBox(width: 6),
                        FilledButton(
                          onPressed: busyAction ? null : () => _respond(other, true),
                          style: FilledButton.styleFrom(
                            backgroundColor: acceptGreen,
                            foregroundColor: Colors.white,
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: const Text('Accept', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                        ),
                      ],
                    );
                  }
                  return Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: isDark ? Colors.white.withOpacity(.06) : Colors.black.withOpacity(.05),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      'Pending',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted),
                    ),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final compact = constraints.maxWidth < 380;
                      final identity = Row(
                        children: [
                          _buildAvatar(
                            avatarUrl: avatarUrl,
                            name: name,
                            textPrimary: textPrimary,
                            isDark: isDark,
                            radius: 20,
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: textPrimary),
                                      ),
                                    ),
                                    if (timeLabel.isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          timeLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11, color: muted),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 3,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    if (code.isNotEmpty) _buildCodeBadge(code, isDark, hairline, muted),
                                    Text(
                                      incoming ? 'Sent you a request' : 'Waiting for approval',
                                      style: TextStyle(fontSize: 11.5, color: muted),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                      if (compact && incoming) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            identity,
                            const SizedBox(height: 10),
                            Align(
                              alignment: Alignment.centerRight,
                              child: buildActions(),
                            ),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: identity),
                          const SizedBox(width: 8),
                          buildActions(),
                        ],
                      );
                    },
                  ),
                );
              }),
              if (i < pendingLinks.length - 1) Divider(height: 1, thickness: 1, color: hairline),
            ],
          ],
        ),
      );
    }

    Widget buildPrivacyTab() {
      return Column(
        children: [
          if (self != null)
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('YOUR FRIEND ID', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 0.7, color: muted)),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: SelectableText(
                          myCode ?? '',
                          style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: textPrimary, letterSpacing: 0.4),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Copy Friend ID',
                        icon: Icon(Icons.copy_rounded, size: 18, color: accent),
                        onPressed: myCode == null ? null : () {
                          Clipboard.setData(ClipboardData(text: myCode));
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Copied $myCode')));
                        },
                      ),
                    ],
                  ),
                  Divider(height: 18, color: hairline),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text('Share my activity status', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
                    subtitle: Text('Only visible to accepted friends.', style: TextStyle(fontSize: 12, color: muted)),
                    value: showOnline,
                    onChanged: _setShowOnline,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text('Discoverable by name', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
                    subtitle: Text('Exact Client ID lookup always works.', style: TextStyle(fontSize: 12, color: muted)),
                    value: discoverableByName,
                    onChanged: _setDiscoverableByName,
                  ),
                  if (CallService.isAndroid) ...[
                    Divider(height: 18, color: hairline),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(Icons.ring_volume_rounded, size: 20, color: unreadBadgeColor),
                      title: Text('Full-screen incoming calls', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
                      subtitle: Text('Allow lock-screen & pop-up call alerts (Android 14+).', style: TextStyle(fontSize: 12, color: muted)),
                      trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                      onTap: () async {
                        final can = await CallService.canUseFullScreenIntent();
                        if (!mounted) return;
                        if (can) {
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            const SnackBar(
                              behavior: SnackBarBehavior.floating,
                              content: Text('Full-screen incoming calls are already allowed!'),
                            ),
                          );
                        } else {
                          await CallService.requestFullScreenIntent();
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('FOCUS PROFILE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 0.7, color: muted)),
                const SizedBox(height: 10),
                TextField(
                  controller: focusInput,
                  maxLength: 100,
                  style: TextStyle(fontSize: 14, color: textPrimary),
                  decoration: InputDecoration(
                    hintText: 'What are you focusing on?',
                    hintStyle: TextStyle(color: muted, fontSize: 13),
                    filled: true,
                    fillColor: bg,
                    counterText: '',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: hairline),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: hairline),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text('Share current focus', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
                  value: showFocus,
                  onChanged: (v) => setState(() => showFocus = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text('Show achievements', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: textPrimary)),
                  value: showAchievements,
                  onChanged: (v) => setState(() => showAchievements = v),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: focusLoaded ? _saveFocus : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: cs.onPrimary,
                      minimumSize: const Size.fromHeight(40),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    child: const Text('Save changes', style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(
          'Friends & chat',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: textPrimary),
        ),
        actions: [
          if (myCode != null && MediaQuery.sizeOf(context).width >= 460)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: TextButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: myCode));
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Copied $myCode')));
                },
                icon: Icon(Icons.copy_rounded, size: 14, color: muted),
                label: Text(myCode, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: muted)),
                style: TextButton.styleFrom(
                  backgroundColor: surface,
                  side: BorderSide(color: hairline),
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ),
          IconButton(
            onPressed: _refreshing ? null : _load,
            icon: _refreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(Icons.refresh_rounded, size: 20, color: muted),
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: busy
          ? const Center(child: CircularProgressIndicator())
          : FriendsWorkspace(
              onClose: () => setState(() => activeFriend = null),
              conversation: activeFriend == null
                  ? null
                  : FriendChatScreen(
                      key: ValueKey(activeFriend),
                      friendId: activeFriend!,
                      name: profiles[activeFriend]?['display_name'] as String? ?? 'Friend',
                      avatarUrl: profiles[activeFriend]?['avatar_url'] as String?,
                      isOnline: _isOnline(profiles[activeFriend]),
                      onClose: () => setState(() => activeFriend = null),
                    ),
              directory: ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: cs.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.error_outline_rounded, size: 18, color: cs.onErrorContainer),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                error!,
                                style: TextStyle(fontSize: 13, color: cs.onErrorContainer),
                              ),
                            ),
                            TextButton.icon(
                              onPressed: (loading || _refreshing) ? null : _load,
                              icon: const Icon(Icons.refresh_rounded, size: 16),
                              label: const Text('Retry'),
                              style: TextButton.styleFrom(
                                foregroundColor: cs.onErrorContainer,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  buildSegmentedTabs(),
                  const SizedBox(height: 14),
                  if (_activeTab == 0) buildFriendsTab(),
                  if (_activeTab == 1) buildRequestsTab(),
                  if (_activeTab == 2) buildPrivacyTab(),
                ],
              ),
            ),
    );
  }
}

String friendThreadId(String a, String b) =>
    a.compareTo(b) < 0 ? '${a}_$b' : '${b}_$a';

/// A dedicated profile route rather than a cramped modal dialog.
/// Uses the application's active ThemeData so every PageClock palette works.
void openFriendProfile(BuildContext context, String friendId, {bool fromChat = false}) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => FriendProfileScreen(friendId: friendId, fromChat: fromChat),
  ));
}

class FriendProfileScreen extends StatefulWidget {
  const FriendProfileScreen({super.key, required this.friendId, this.fromChat = false});
  final String friendId;
  final bool fromChat;

  @override
  State<FriendProfileScreen> createState() => _FriendProfileScreenState();
}

class _FriendProfileScreenState extends State<FriendProfileScreen> {
  late Future<Map<String, dynamic>?> profile;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    profile = _loadProfile();
  }

  Future<Map<String, dynamic>?> _loadProfile() async {
    final row = await Supabase.instance.client.from('friend_profiles')
        .select('display_name,friend_code,avatar_url')
        .eq('user_id', widget.friendId).maybeSingle();
    if (row == null) return null;
    try {
      final presence = await Supabase.instance.client.rpc('friend_presence_view',params:{'other':widget.friendId});
      if (presence is List && presence.isNotEmpty) row.addAll(Map<String,dynamic>.from(presence.first as Map));
    } catch (_) { /* Private when unavailable. */ }
    try {
      final focus = await Supabase.instance.client.rpc('friend_focus_view',
        params: {'other': widget.friendId});
      if (focus is List && focus.isNotEmpty) {
        row.addAll(Map<String, dynamic>.from(focus.first as Map));
      }
    } catch (_) { /* Profile still works before the migration is deployed. */ }
    try {
      final stats = await Supabase.instance.client.rpc('friend_stats_view',
        params: {'other': widget.friendId});
      if (stats is List && stats.isNotEmpty) {
        row.addAll(Map<String, dynamic>.from(stats.first as Map));
      }
    } catch (_) { /* Stats gracefully default to 0 until migration 0012 is deployed. */ }
    return row;
  }

  String _activity(Map<String, dynamic> row) {
    if (row['show_online'] != true) return 'Activity hidden';
    final seen = DateTime.tryParse(row['last_seen_at'] as String? ?? '');
    if (seen == null) return 'Last seen unavailable';
    final age = DateTime.now().toUtc().difference(seen.toUtc());
    if (!age.isNegative && age < _kOnlineThreshold) return 'Online';
    // Never reveal a precise timestamp unless the user opted into presence.
    final local = TimeOfDay.fromDateTime(seen.toLocal()).format(context);
    return 'Last seen ${MaterialLocalizations.of(context).formatMediumDate(seen.toLocal())} at $local';
  }

  String _initials(String name) => _safeAvatarInitials(name);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final bg = theme.scaffoldBackgroundColor;
    final cardBorder = cs.outlineVariant;
    final muted = cs.onSurfaceVariant;
    final textPrimary = cs.onSurface;
    final accentBlue = cs.primary;
    final onlineGreen = isDark ? const Color(0xFF3FB950) : const Color(0xFF1A7F37);

    return Scaffold(
      backgroundColor: bg,
      body: FutureBuilder<Map<String, dynamic>?>(
        future: profile,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return SafeArea(
              child: Stack(
                children: [
                  Positioned(
                    top: 8,
                    left: 8,
                    child: IconButton(
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: Icon(Icons.arrow_back_rounded, color: textPrimary),
                    ),
                  ),
                  const Center(child: CircularProgressIndicator()),
                ],
              ),
            );
          }
          if (snapshot.hasError || snapshot.data == null) {
            return SafeArea(
              child: Stack(
                children: [
                  Positioned(
                    top: 8,
                    left: 8,
                    child: IconButton(
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: Icon(Icons.arrow_back_rounded, color: textPrimary),
                    ),
                  ),
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('Unable to load this friend profile.', style: TextStyle(color: textPrimary)),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: () => setState(_reload),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }
          final row = snapshot.data!;
          final name = row['display_name'] as String? ?? 'PageClock friend';
          final code = row['friend_code'] as String? ?? '';
          final activity = _activity(row);
          final isOnline = activity == 'Online';
          final focusLabel = (row['focus_label'] as String? ?? '').trim();
          final avatarUrl = (row['avatar_url'] as String? ?? '').trim();
          final hasAvatar = avatarUrl.startsWith('https://');
          final dayStreak = (row['day_streak'] as num?)?.toInt() ?? 0;
          final bestStreak = (row['best_streak'] as num?)?.toInt() ?? 0;
          final totalMinutes = (row['total_minutes'] as num?)?.toInt() ?? 0;
          final sessionsCount = (row['sessions_count'] as num?)?.toInt() ?? 0;
          final showAchievements = row['show_achievements'] != false;
          final totalHours = totalMinutes ~/ 60;
          final joinedDt = DateTime.tryParse(row['joined_at'] as String? ?? '')?.toLocal();
          const months = ['January','February','March','April','May','June','July','August','September','October','November','December'];
          final joinedText = joinedDt == null ? null : 'Joined ${months[joinedDt.month - 1]} ${joinedDt.year}';
          String formatFocus(int mins) {
            if (mins < 60) return '${mins}m';
            final h = mins ~/ 60;
            final m = mins % 60;
            return m == 0 ? '${h}h' : '${h}h ${m}m';
          }
          int nextTier(int cur, List<int> tiers) {
            for (final t in tiers) { if (cur < t) return t; }
            return tiers.last;
          }
          int tierLevel(int cur, List<int> tiers) {
            int lvl = 1;
            for (final t in tiers) { if (cur >= t) lvl++; }
            return lvl.clamp(1, tiers.length);
          }

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 36),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ── Top Profile Header ─────────────────────────────
                    Container(
                      width: double.infinity,
                      height: 200,
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerLow,
                        border: Border(bottom: BorderSide(color: cardBorder)),
                      ),
                      child: SafeArea(
                        bottom: false,
                        child: Stack(
                          children: [
                            Positioned(
                              left: 8,
                              top: 6,
                              child: IconButton(
                                tooltip: 'Back',
                                onPressed: () => Navigator.of(context).maybePop(),
                                icon: Icon(Icons.arrow_back_rounded, color: textPrimary),
                              ),
                            ),
                            Positioned(
                              right: 8,
                              top: 6,
                              child: IconButton(
                                tooltip: 'Refresh profile',
                                onPressed: () => setState(_reload),
                                icon: Icon(Icons.refresh_rounded, color: textPrimary),
                              ),
                            ),
                            Align(
                              alignment: Alignment.bottomCenter,
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 18),
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Container(
                                      width: 112,
                                      height: 112,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: cs.primaryContainer,
                                        border: Border.all(color: cs.surface, width: 4),
                                      ),
                                      child: ClipOval(
                                        child: hasAvatar
                                            ? Image.network(
                                                avatarUrl,
                                                width: 104,
                                                height: 104,
                                                fit: BoxFit.cover,
                                                webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                                                errorBuilder: (_, __, ___) => Center(
                                                  child: Text(
                                                    _initials(name),
                                                    style: TextStyle(
                                                      fontSize: 36,
                                                      fontWeight: FontWeight.w900,
                                                      color: cs.onPrimaryContainer,
                                                    ),
                                                  ),
                                                ),
                                              )
                                            : Center(
                                                child: Text(
                                                  _initials(name),
                                                  style: TextStyle(
                                                    fontSize: 36,
                                                    fontWeight: FontWeight.w900,
                                                    color: cs.onPrimaryContainer,
                                                  ),
                                                ),
                                              ),
                                      ),
                                    ),
                                    if (isOnline)
                                      Positioned(
                                        right: 4,
                                        bottom: 4,
                                        child: Container(
                                          width: 22,
                                          height: 22,
                                          decoration: BoxDecoration(
                                            color: onlineGreen,
                                            shape: BoxShape.circle,
                                            border: Border.all(color: cs.surface, width: 3),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                    // ── Identity & Actions ─────────────────────────────
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(
                                child: Text(
                                  name,
                                  style: TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w900,
                                    color: textPrimary,
                                    letterSpacing: -0.5,
                                  ),
                                ),
                              ),
                              if (code.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: cardBorder.withOpacity(.35),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: cardBorder),
                                  ),
                                  child: Text(
                                    code,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: textPrimary,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          if (joinedText != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              joinedText,
                              style: TextStyle(fontSize: 14, color: muted),
                            ),
                          ],
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Icon(
                                isOnline ? Icons.circle : Icons.schedule_rounded,
                                size: 12,
                                color: isOnline ? onlineGreen : muted,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  activity,
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: isOnline ? onlineGreen : muted,
                                    fontWeight: isOnline ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Text(
                                '$sessionsCount Sessions',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                  color: accentBlue,
                                ),
                              ),
                              if (focusLabel.isNotEmpty) ...[
                                const SizedBox(width: 14),
                                Flexible(
                                  child: Text(
                                    focusLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, color: muted, fontWeight: FontWeight.w600),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 16),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () {
                                    if (widget.fromChat) {
                                      Navigator.of(context).maybePop();
                                      return;
                                    }
                                    Navigator.of(context).push(
                                      MaterialPageRoute<void>(
                                        builder: (_) => FriendChatScreen(
                                          friendId: widget.friendId,
                                          name: name,
                                          avatarUrl: hasAvatar ? avatarUrl : null,
                                          isOnline: isOnline,
                                          onClose: () => Navigator.of(context).maybePop(),
                                        ),
                                      ),
                                    );
                                  },
                                  icon: Icon(Icons.chat_bubble_outline_rounded, color: accentBlue),
                                  label: Text(
                                    'MESSAGE',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 0.6,
                                      color: accentBlue,
                                    ),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size.fromHeight(48),
                                    side: BorderSide(color: cardBorder, width: 2),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              OutlinedButton(
                                onPressed: code.isEmpty
                                    ? null
                                    : () {
                                        Clipboard.setData(ClipboardData(text: code));
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          SnackBar(content: Text('Copied Friend ID: $code')),
                                        );
                                      },
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(52, 48),
                                  padding: EdgeInsets.zero,
                                  side: BorderSide(color: cardBorder, width: 2),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                ),
                                child: Icon(Icons.ios_share_rounded, color: accentBlue),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: 20),
                    Divider(height: 1, color: cardBorder),
                    const SizedBox(height: 20),

                    // ── Statistics 2x2 Grid (matches ClientProfileScreen) ─
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Statistics',
                            style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w900,
                              color: textPrimary,
                            ),
                          ),
                          const SizedBox(height: 14),
                          Row(
                            children: [
                              Expanded(
                                child: _FriendStatTile(
                                  icon: Icons.local_fire_department_rounded,
                                  iconColor: const Color(0xFFFF9600),
                                  value: '$dayStreak',
                                  label: 'Day streak',
                                  borderColor: cardBorder,
                                  textColor: textPrimary,
                                  mutedColor: muted,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: _FriendStatTile(
                                  icon: Icons.bolt_rounded,
                                  iconColor: const Color(0xFFFFC800),
                                  value: formatFocus(totalMinutes),
                                  label: 'Total focus',
                                  borderColor: cardBorder,
                                  textColor: textPrimary,
                                  mutedColor: muted,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: _FriendStatTile(
                                  icon: Icons.diamond_rounded,
                                  iconColor: accentBlue,
                                  value: '$bestStreak',
                                  label: 'Best streak',
                                  badge: bestStreak > 0 ? 'RECORD' : null,
                                  borderColor: cardBorder,
                                  textColor: textPrimary,
                                  mutedColor: muted,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: _FriendStatTile(
                                  icon: Icons.workspace_premium_rounded,
                                  iconColor: const Color(0xFFFFC800),
                                  value: '$sessionsCount',
                                  label: 'Sessions',
                                  borderColor: cardBorder,
                                  textColor: textPrimary,
                                  mutedColor: muted,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                    if (showAchievements) ...[
                      const SizedBox(height: 26),

                      // ── Achievements (matches ClientProfileScreen) ──────
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Achievements',
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w900,
                                color: textPrimary,
                              ),
                            ),
                            const SizedBox(height: 14),
                            Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: cardBorder, width: 1.5),
                              ),
                              child: Column(
                                children: [
                                  _FriendAchievementRow(
                                    title: 'Legendary',
                                    subtitle: 'Reach ${nextTier(dayStreak, const [3, 7, 14, 30, 60, 100, 180])} day streak',
                                    current: dayStreak,
                                    target: nextTier(dayStreak, const [3, 7, 14, 30, 60, 100, 180]),
                                    level: tierLevel(dayStreak, const [3, 7, 14, 30, 60, 100, 180]),
                                    color: const Color(0xFF1D56A8),
                                    icon: Icons.emoji_events_rounded,
                                    iconColor: const Color(0xFFFFC800),
                                    textColor: textPrimary,
                                    mutedColor: muted,
                                    trackColor: cardBorder,
                                  ),
                                  Divider(height: 1, color: cardBorder),
                                  _FriendAchievementRow(
                                    title: 'Challenger',
                                    subtitle: 'Focus for ${nextTier(totalHours, const [1, 5, 10, 25, 50, 100, 250])} total hours',
                                    current: totalHours,
                                    target: nextTier(totalHours, const [1, 5, 10, 25, 50, 100, 250]),
                                    level: tierLevel(totalHours, const [1, 5, 10, 25, 50, 100, 250]),
                                    color: const Color(0xFF7E3AF2),
                                    icon: Icons.schedule_rounded,
                                    iconColor: Colors.white,
                                    textColor: textPrimary,
                                    mutedColor: muted,
                                    trackColor: cardBorder,
                                  ),
                                  Divider(height: 1, color: cardBorder),
                                  _FriendAchievementRow(
                                    title: 'Wildfire',
                                    subtitle: 'Complete ${nextTier(sessionsCount, const [5, 10, 25, 50, 100, 250, 500])} focus sessions',
                                    current: sessionsCount,
                                    target: nextTier(sessionsCount, const [5, 10, 25, 50, 100, 250, 500]),
                                    level: tierLevel(sessionsCount, const [5, 10, 25, 50, 100, 250, 500]),
                                    color: const Color(0xFFC62828),
                                    icon: Icons.local_fire_department_rounded,
                                    iconColor: const Color(0xFFFFC800),
                                    textColor: textPrimary,
                                    mutedColor: muted,
                                    trackColor: cardBorder,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FriendStatTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String value;
  final String label;
  final String? badge;
  final Color borderColor;
  final Color textColor;
  final Color mutedColor;

  const _FriendStatTile({
    required this.icon,
    required this.iconColor,
    required this.value,
    required this.label,
    this.badge,
    required this.borderColor,
    required this.textColor,
    required this.mutedColor,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: borderColor, width: 1.5),
          ),
          child: Row(
            children: [
              Icon(icon, color: iconColor, size: 26),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: textColor,
                      ),
                    ),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: mutedColor),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (badge != null)
          Positioned(
            top: -8,
            right: 10,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                badge!,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w900,
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _FriendAchievementRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final int current;
  final int target;
  final int level;
  final Color color;
  final IconData icon;
  final Color iconColor;
  final Color textColor;
  final Color mutedColor;
  final Color trackColor;

  const _FriendAchievementRow({
    required this.title,
    required this.subtitle,
    required this.current,
    required this.target,
    required this.level,
    required this.color,
    required this.icon,
    required this.iconColor,
    required this.textColor,
    required this.mutedColor,
    required this.trackColor,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Container(
            constraints: const BoxConstraints(minWidth: 68, minHeight: 82),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: iconColor, size: 32),
                const SizedBox(height: 6),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    'LEVEL $level',
                    maxLines: 1,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w900,
                      color: Colors.white,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900, color: textColor),
                ),
                const SizedBox(height: 4),
                Text(subtitle, style: TextStyle(fontSize: 13, color: mutedColor)),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value: (current / target).clamp(0.0, 1.0),
                          minHeight: 12,
                          backgroundColor: trackColor,
                          valueColor: const AlwaysStoppedAnimation(Color(0xFFFFC800)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '$current/$target',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: mutedColor),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class FriendChatScreen extends StatefulWidget {
  const FriendChatScreen({
    super.key,
    required this.friendId,
    required this.name,
    this.avatarUrl,
    this.isOnline = false,
    this.onClose,
  });
  final VoidCallback? onClose;
  final String friendId, name;
  final String? avatarUrl;
  final bool isOnline;
  @override State<FriendChatScreen> createState()=>_FriendChatScreenState();
}
class _FriendChatScreenState extends State<FriendChatScreen>
    with WidgetsBindingObserver {
  final input=TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  bool sending=false;
  bool _initialLoading = true;
  bool _hiddenLoaded = false;
  bool _isResumed = true;
  bool _canSeeReadReceipts = true;
  bool _myShowReadReceipts = true;
  bool _extendedSelectOk = true;
  bool _disappearSupported = true;
  bool _isMuted = false;
  bool _peerTyping = false;
  bool _searching = false;
  bool _sentTyping = false;
  int _disappearSeconds = 0;
  String _searchQuery = '';
  ChatThemePreset _chatTheme = ChatThemePreset.presets.first;
  String? _loadError;
  String? pendingBody, pendingId;
  String? _editingMessageId;
  String? _editingOriginalBody;
  FriendUnreadNotifier? _unreadNotifier;
  RealtimeChannel? _typingChannel;
  RealtimeChannel? _settingsChannel;
  Timer? _typingStopTimer;
  Timer? _typingDebounce;
  Timer? _typingHeartbeat;
  Timer? _expiryTimer;
  DateTime? _nextExpiryUtc;
  final Set<String> _seenPeerMsgIds = {};
  final Set<String> _hiddenIds = {};
  final List<Map<String, dynamic>> _optimisticMessages = [];
  List<Map<String, dynamic>> _cachedMessages = [];
  List<Map<String, dynamic>> _latestStreamRows = const [];
  Stream<List<Map<String,dynamic>>>? messagesStream;
  @override void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) {
      _isResumed = lifecycle == AppLifecycleState.resumed;
    }
    WidgetsBinding.instance.addObserver(this);
    input.addListener(_onInputChanged);
    _searchCtrl.addListener(_onSearchChanged);
    _loadLocalChatPrefs();
    connect();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isResumed) return;
      _cacheUnreadNotifier();
      final notifier = _unreadNotifier;
      notifier?.setActiveFriend(widget.friendId);
      notifier?.markRead(widget.friendId);
    });
  }

  void _onSearchChanged() {
    final next = _searchCtrl.text.trim();
    if (next != _searchQuery && mounted) {
      setState(() => _searchQuery = next);
    }
  }

  Future<void> _loadLocalChatPrefs() async {
    try {
      final preset = await ChatLocalPreferences.loadThemeForFriend(widget.friendId);
      final muted = await ChatLocalPreferences.isFriendMuted(widget.friendId);
      if (!mounted) return;
      setState(() {
        _chatTheme = preset;
        _isMuted = muted;
      });
    } catch (_) {}
  }

  void _cacheUnreadNotifier() {
    try {
      _unreadNotifier = ProviderScope.containerOf(context, listen: false)
          .read(friendUnreadProvider.notifier);
    } catch (_) {}
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cacheUnreadNotifier();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    _isResumed = resumed;
    final notifier = _unreadNotifier;
    if (notifier == null) return;
    if (resumed) {
      notifier.setActiveFriend(widget.friendId);
      notifier.markRead(widget.friendId);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      notifier.clearActiveFriendIf(widget.friendId);
      _typingHeartbeat?.cancel();
      _typingDebounce?.cancel();
      if (_sentTyping) {
        _sentTyping = false;
        try {
          final me = Supabase.instance.client.auth.currentUser?.id;
          if (me != null) _sendTypingSignal(me, false);
        } catch (_) {}
      }
    }
  }

  void _markReadForMessages(List<Map<String, dynamic>> messages) {
    if (!_isResumed || !mounted) return;
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;
    bool hasNewPeer = false;
    for (final m in messages) {
      if (m['sender'] == widget.friendId && m['recipient'] == me) {
        final id = m['id']?.toString();
        if (id != null && _seenPeerMsgIds.add(id)) {
          hasNewPeer = true;
        }
      }
    }
    if (hasNewPeer) {
      final notifier = _unreadNotifier;
      if (notifier != null) {
        Future.microtask(() {
          if (mounted && _isResumed) {
            notifier.markRead(widget.friendId);
          }
        });
      }
    }
  }

  void connect() {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;
    final threadId = friendThreadId(me, widget.friendId);
    _fetchMessages(me, threadId);
    _fetchHiddenAndPrivacy(me);
    _fetchDisappearSettings(me, threadId);
    _setupRealtimeChannels(me, threadId);
    messagesStream = Supabase.instance.client.from('friend_chat_messages')
        .stream(primaryKey:['id']).eq('thread_id', threadId)
        .order('created_at',ascending:false).limit(200);
  }

  void _teardownRealtimeChannels() {
    final sb = Supabase.instance.client;
    if (_typingChannel != null) {
      sb.removeChannel(_typingChannel!);
      _typingChannel = null;
    }
    if (_settingsChannel != null) {
      sb.removeChannel(_settingsChannel!);
      _settingsChannel = null;
    }
  }

  void _setupRealtimeChannels(String me, String threadId) {
    _teardownRealtimeChannels();
    final sb = Supabase.instance.client;

    _typingChannel = sb
        .channel(
          'chat-typing-$threadId',
          opts: const RealtimeChannelConfig(private: true),
        )
        .onBroadcast(
          event: 'typing',
          callback: (payload) {
            if (!mounted) return;
            if (payload['sender']?.toString() != widget.friendId) return;
            final isTyping = payload['typing'] == true;
            _typingStopTimer?.cancel();
            if (isTyping != _peerTyping) {
              setState(() => _peerTyping = isTyping);
            }
            if (isTyping) {
              _typingStopTimer = Timer(const Duration(seconds: 4), () {
                if (mounted && _peerTyping) {
                  setState(() => _peerTyping = false);
                }
              });
            }
          },
        )
        .subscribe();

    _settingsChannel = sb
        .channel('chat-settings-$threadId')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'friend_chat_settings',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'thread_id',
            value: threadId,
          ),
          callback: (payload) {
            if (!mounted) return;
            final raw = payload.newRecord['disappear_after_seconds'];
            final secs = raw is int ? raw : int.tryParse(raw?.toString() ?? '') ?? 0;
            if (secs != _disappearSeconds) {
              setState(() => _disappearSeconds = secs);
            }
          },
        )
        .subscribe();
  }

  void _onInputChanged() {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null || _typingChannel == null) return;
    final hasText = input.text.trim().isNotEmpty && _editingMessageId == null;
    if (!hasText) {
      _typingDebounce?.cancel();
      _typingHeartbeat?.cancel();
      if (_sentTyping) {
        _sentTyping = false;
        _sendTypingSignal(me, false);
      }
      return;
    }
    if (!_sentTyping) {
      _sentTyping = true;
      _sendTypingSignal(me, true);
      _typingHeartbeat?.cancel();
      _typingHeartbeat = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        if (!mounted || !_sentTyping) {
          _typingHeartbeat?.cancel();
          return;
        }
        _sendTypingSignal(me, true);
      });
    }
    _typingDebounce?.cancel();
    _typingDebounce = Timer(const Duration(seconds: 2), () {
      _typingHeartbeat?.cancel();
      _sentTyping = false;
      _sendTypingSignal(me, false);
    });
  }

  void _sendTypingSignal(String me, bool isTyping) {
    final ch = _typingChannel;
    if (ch == null) return;
    try {
      ch.sendBroadcastMessage(
        event: 'typing',
        payload: {'sender': me, 'typing': isTyping},
      );
    } catch (_) {}
  }

  bool _isMissingSchemaError(Object e, {bool function = false}) {
    if (e is PostgrestException) {
      final code = e.code ?? '';
      if (function) {
        return code == '42883' || code == 'PGRST202';
      }
      return code == '42703' || code == 'PGRST204' || code == '42P01' || code == 'PGRST205';
    }
    return false;
  }

  Future<void> _fetchDisappearSettings(String me, String threadId) async {
    try {
      final row = await Supabase.instance.client
          .from('friend_chat_settings')
          .select('disappear_after_seconds')
          .eq('thread_id', threadId)
          .maybeSingle();
      if (!mounted || Supabase.instance.client.auth.currentUser?.id != me) return;
      final raw = row?['disappear_after_seconds'];
      final secs = raw is int ? raw : int.tryParse(raw?.toString() ?? '') ?? 0;
      if (secs != _disappearSeconds) {
        setState(() => _disappearSeconds = secs);
      }
    } catch (e) {
      if (_isMissingSchemaError(e)) {
        _disappearSupported = false;
      }
    }
  }

  Future<void> _fetchHiddenAndPrivacy(String me) async {
    try {
      final rows = await Supabase.instance.client
          .from('friend_chat_hidden')
          .select('message_id')
          .eq('user_id', me);
      if (!mounted) return;
      final ids = (rows as List)
          .map((e) => (e as Map)['message_id']?.toString())
          .whereType<String>()
          .toSet();
      setState(() {
        _hiddenIds
          ..clear()
          ..addAll(ids);
        _hiddenLoaded = true;
      });
    } catch (_) {
      // Migration 0020 may not be applied yet.
      if (mounted) {
        setState(() => _hiddenLoaded = true);
      }
    }
    try {
      final myProfile = await Supabase.instance.client
          .from('friend_profiles')
          .select('show_read_receipts')
          .eq('user_id', me)
          .maybeSingle();
      if (mounted && myProfile != null && myProfile['show_read_receipts'] is bool) {
        final mine = myProfile['show_read_receipts'] as bool;
        if (mine != _myShowReadReceipts) {
          setState(() => _myShowReadReceipts = mine);
        }
      }
    } catch (_) {}
    try {
      final muteRow = await Supabase.instance.client
          .from('friend_chat_mutes')
          .select('muted_user_id')
          .eq('user_id', me)
          .eq('muted_user_id', widget.friendId)
          .maybeSingle();
      final serverMuted = muteRow != null;
      await ChatLocalPreferences.setFriendMuted(widget.friendId, serverMuted);
      if (mounted && serverMuted != _isMuted) {
        setState(() => _isMuted = serverMuted);
      }
    } catch (_) {
      // Migration 0023 may not be applied yet; keep local mute preference.
    }
    try {
      final canSee = await Supabase.instance.client.rpc(
        'friend_can_see_read_receipts',
        params: {'other': widget.friendId},
      );
      if (mounted && canSee is bool && canSee != _canSeeReadReceipts) {
        setState(() => _canSeeReadReceipts = canSee);
      }
    } catch (_) {
      // Default remains true before migration 0020.
    }
  }

  Future<void> _fetchMessages(String me, String threadId) async {
    try {
      dynamic rows;
      if (_extendedSelectOk && _disappearSupported) {
        try {
          rows = await Supabase.instance.client
              .from('friend_chat_messages')
              .select('id,sender,recipient,body,created_at,thread_id,delivered_at,read_at,edited_at,deleted_at,expires_at')
              .eq('thread_id', threadId)
              .order('created_at', ascending: false)
              .limit(200);
        } catch (e) {
          if (_isMissingSchemaError(e)) {
            _disappearSupported = false;
          } else {
            rethrow;
          }
        }
      }
      if (rows == null && _extendedSelectOk) {
        try {
          rows = await Supabase.instance.client
              .from('friend_chat_messages')
              .select('id,sender,recipient,body,created_at,thread_id,delivered_at,read_at,edited_at,deleted_at')
              .eq('thread_id', threadId)
              .order('created_at', ascending: false)
              .limit(200);
        } catch (e) {
          if (_isMissingSchemaError(e)) {
            _extendedSelectOk = false;
          } else {
            rethrow;
          }
        }
      }
      rows ??= await Supabase.instance.client
          .from('friend_chat_messages')
          .select('id,sender,recipient,body,created_at,thread_id')
          .eq('thread_id', threadId)
          .order('created_at', ascending: false)
          .limit(200);
      if (!mounted || Supabase.instance.client.auth.currentUser?.id != me) return;
      final list = (rows as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final serverIds = list.map((e) => e['id']?.toString()).whereType<String>().toSet();
      setState(() {
        _cachedMessages = list;
        _optimisticMessages.removeWhere((o) => serverIds.contains(o['id']?.toString()));
        _initialLoading = false;
        _loadError = null;
      });
      _markReadForMessages(list);
    } catch (_) {
      if (!mounted || Supabase.instance.client.auth.currentUser?.id != me) return;
      setState(() {
        _initialLoading = false;
        _loadError = 'Could not load messages. Tap refresh to retry.';
      });
    }
  }
  @override void dispose(){
    WidgetsBinding.instance.removeObserver(this);
    _typingStopTimer?.cancel();
    _typingDebounce?.cancel();
    _typingHeartbeat?.cancel();
    _expiryTimer?.cancel();
    try {
      final me = Supabase.instance.client.auth.currentUser?.id;
      if (me != null && _sentTyping) {
        _sendTypingSignal(me, false);
      }
      _teardownRealtimeChannels();
    } catch (_) {}
    input.removeListener(_onInputChanged);
    _searchCtrl.removeListener(_onSearchChanged);
    final notifier = _unreadNotifier;
    final friendId = widget.friendId;
    if (notifier != null) {
      Future.microtask(() => notifier.clearActiveFriendIf(friendId));
    }
    input.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  String _initials(String name) => _safeAvatarInitials(name);

  String _formatTime(String? raw) {
    final dt = DateTime.tryParse(raw ?? '');
    if (dt == null) return '';
    return TimeOfDay.fromDateTime(dt.toLocal()).format(context);
  }

  String _formatFullTimestamp(String? raw) {
    final dt = DateTime.tryParse(raw ?? '')?.toLocal();
    if (dt == null) return '—';
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final time = TimeOfDay.fromDateTime(dt).format(context);
    return '${months[dt.month - 1]} ${dt.day}, ${dt.year} · $time';
  }

  String _dateLabel(DateTime local) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(local.year, local.month, local.day);
    if (day == today) return 'Today';
    if (day == DateTime(today.year, today.month, today.day - 1)) {
      return 'Yesterday';
    }
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${months[day.month - 1]} ${day.day}, ${day.year}';
  }

  bool _canEdit(Map<String, dynamic> m) {
    if (m['deleted_at'] != null || m['_local_status'] != null) return false;
    final created = DateTime.tryParse(m['created_at']?.toString() ?? '');
    if (created == null) return false;
    return DateTime.now().toUtc().difference(created.toUtc()) <=
        const Duration(minutes: 15);
  }

  bool _canUnsend(Map<String, dynamic> m) {
    if (m['deleted_at'] != null || m['_local_status'] != null) return false;
    final created = DateTime.tryParse(m['created_at']?.toString() ?? '');
    if (created == null) return false;
    return DateTime.now().toUtc().difference(created.toUtc()) <=
        const Duration(hours: 60);
  }

  void _startEdit(Map<String, dynamic> m) {
    final id = m['id']?.toString();
    final body = m['body']?.toString() ?? '';
    if (id == null || id.isEmpty) return;
    setState(() {
      _editingMessageId = id;
      _editingOriginalBody = body;
      input.text = body;
      input.selection = TextSelection.fromPosition(
        TextPosition(offset: body.length),
      );
    });
  }

  void _cancelEdit() {
    setState(() {
      _editingMessageId = null;
      _editingOriginalBody = null;
      input.clear();
    });
  }

  Future<void> _commitEdit() async {
    final editId = _editingMessageId;
    final newBody = input.text.trim();
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (editId == null || me == null || newBody.isEmpty || sending) return;
    if (newBody == (_editingOriginalBody ?? '').trim()) {
      _cancelEdit();
      return;
    }
    if (newBody.length > 2000) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Message is too long (maximum 2,000 characters).'),
        ),
      );
      return;
    }
    setState(() => sending = true);
    try {
      final res = await Supabase.instance.client.rpc(
        'friend_chat_edit_message',
        params: {'p_message_id': editId, 'p_new_body': newBody},
      );
      if (!mounted) return;
      final editedIso = (res is Map ? res['edited_at']?.toString() : null) ??
          DateTime.now().toUtc().toIso8601String();
      setState(() {
        _cachedMessages = _cachedMessages.map((row) {
          if (row['id']?.toString() == editId) {
            return {...row, 'body': newBody, 'edited_at': editedIso};
          }
          return row;
        }).toList();
        _editingMessageId = null;
        _editingOriginalBody = null;
        input.clear();
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not edit message: ${_friendlyRpcError(e)}')),
        );
      }
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  String _friendlyRpcError(Object e) {
    final msg = e.toString();
    if (msg.contains('15 minutes')) return '15-minute edit window expired.';
    if (msg.contains('60 hours')) return '60-hour unsend window expired.';
    if (msg.contains('deleted message')) return 'Message was already deleted.';
    if (msg.contains('expired message')) return 'Message has expired.';
    if (msg.contains('accepted friends')) return 'You are no longer friends.';
    return 'Please try again.';
  }

  Future<void> _deleteForMe(String messageId) async {
    setState(() {
      _hiddenIds.add(messageId);
      if (_editingMessageId == messageId) {
        _editingMessageId = null;
        _editingOriginalBody = null;
        input.clear();
      }
    });
    try {
      await Supabase.instance.client.rpc(
        'friend_chat_delete_for_me',
        params: {'p_message_id': messageId},
      );
      _unreadNotifier?.refreshFromServer();
    } catch (_) {
      if (mounted) {
        setState(() => _hiddenIds.remove(messageId));
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not delete message for you.')),
        );
      }
    }
  }

  Future<void> _unsendForEveryone(String messageId) async {
    try {
      final res = await Supabase.instance.client.rpc(
        'friend_chat_unsend_message',
        params: {'p_message_id': messageId},
      );
      if (!mounted) return;
      final delIso = (res is Map ? res['deleted_at']?.toString() : null) ??
          DateTime.now().toUtc().toIso8601String();
      setState(() {
        _cachedMessages = _cachedMessages.map((row) {
          if (row['id']?.toString() == messageId) {
            return {...row, 'body': '', 'deleted_at': delIso};
          }
          return row;
        }).toList();
        if (_editingMessageId == messageId) {
          _editingMessageId = null;
          _editingOriginalBody = null;
          input.clear();
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not unsend message: ${_friendlyRpcError(e)}')),
        );
      }
    }
  }

  void _showMessageInfo(Map<String, dynamic> m) {
    final colors = Theme.of(context).colorScheme;
    final sentAt = m['created_at']?.toString();
    final deliveredAt = m['delivered_at']?.toString();
    final readAt = _canSeeReadReceipts ? m['read_at']?.toString() : null;
    final editedAt = m['edited_at']?.toString();
    final statusLabel = readAt != null
        ? 'Seen by ${widget.name}'
        : deliveredAt != null
            ? 'Delivered'
            : 'Sent';

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Message info',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.primary,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  m['body']?.toString() ?? '',
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: colors.onPrimary, fontSize: 14),
                ),
              ),
              const SizedBox(height: 14),
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: readAt != null
                    ? _MiniSeenAvatar(
                        name: widget.name,
                        avatarUrl: widget.avatarUrl,
                        size: 22,
                      )
                    : Icon(
                        deliveredAt != null
                            ? Icons.done_all_rounded
                            : Icons.check_rounded,
                        color: colors.primary,
                      ),
                title: Text(
                  statusLabel,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  readAt != null
                      ? _formatFullTimestamp(readAt)
                      : deliveredAt != null
                          ? _formatFullTimestamp(deliveredAt)
                          : _formatFullTimestamp(sentAt),
                ),
              ),
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.check_rounded, color: colors.onSurfaceVariant),
                title: const Text('Sent'),
                trailing: Text(
                  _formatFullTimestamp(sentAt),
                  style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
                ),
              ),
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.done_all_rounded, color: colors.onSurfaceVariant),
                title: const Text('Delivered'),
                trailing: Text(
                  deliveredAt != null ? _formatFullTimestamp(deliveredAt) : 'Pending',
                  style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
                ),
              ),
              if (editedAt != null)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.edit_rounded, color: colors.onSurfaceVariant),
                  title: const Text('Edited'),
                  trailing: Text(
                    _formatFullTimestamp(editedAt),
                    style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _showMessageActions(Map<String, dynamic> m, bool mine) {
    final id = m['id']?.toString() ?? '';
    final isDeleted = m['deleted_at'] != null;
    final localStatus = m['_local_status']?.toString();
    if (id.isEmpty) return;

    if (localStatus == 'failed') {
      _retryFailedOptimistic(m);
      return;
    }
    if (localStatus == 'sending') return;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isDeleted)
              ListTile(
                leading: const Icon(Icons.copy_rounded),
                title: const Text('Copy message'),
                onTap: () {
                  Navigator.pop(ctx);
                  Clipboard.setData(
                    ClipboardData(text: m['body']?.toString() ?? ''),
                  );
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Message copied'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                },
              ),
            if (mine && !isDeleted)
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('Message info'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showMessageInfo(m);
                },
              ),
            if (mine && _canEdit(m))
              ListTile(
                leading: const Icon(Icons.edit_rounded),
                title: const Text('Edit message'),
                subtitle: const Text('Within 15 minutes of sending'),
                onTap: () {
                  Navigator.pop(ctx);
                  _startEdit(m);
                },
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                'Delete',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () {
                Navigator.pop(ctx);
                _showDeleteChoices(m, mine);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _confirmClearChat() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Clear chat with ${widget.name}?'),
        content: Text(
          'This removes all messages from your view only. ${widget.name} will still keep their copy.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _clearChat();
            },
            child: const Text('Clear chat'),
          ),
        ],
      ),
    );
  }

  Future<void> _clearChat() async {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;

    final prevCached = List<Map<String, dynamic>>.from(_cachedMessages);
    final prevOptimistic = List<Map<String, dynamic>>.from(_optimisticMessages);
    final prevHidden = Set<String>.from(_hiddenIds);
    final idsToHide = <String>{
      for (final m in _cachedMessages)
        if (m['id']?.toString().isNotEmpty ?? false) m['id'].toString(),
      for (final m in _latestStreamRows)
        if (m['id']?.toString().isNotEmpty ?? false) m['id'].toString(),
    };

    setState(() {
      _hiddenIds.addAll(idsToHide);
      _cachedMessages = [];
      _optimisticMessages.clear();
      _editingMessageId = null;
      _editingOriginalBody = null;
      pendingBody = null;
      pendingId = null;
      input.clear();
    });

    try {
      try {
        await Supabase.instance.client.rpc(
          'friend_chat_clear_thread',
          params: {'other': widget.friendId},
        );
      } catch (e) {
        if (!_isMissingSchemaError(e, function: true)) rethrow;
        if (idsToHide.isEmpty) rethrow;
        await Supabase.instance.client.from('friend_chat_hidden').upsert(
              [
                for (final id in idsToHide)
                  {'user_id': me, 'message_id': id},
              ],
              onConflict: 'user_id,message_id',
              ignoreDuplicates: true,
            );
      }
      await _unreadNotifier?.markRead(widget.friendId);
      await _unreadNotifier?.refreshFromServer();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Chat cleared'),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _cachedMessages = prevCached;
          _optimisticMessages
            ..clear()
            ..addAll(prevOptimistic);
          _hiddenIds
            ..clear()
            ..addAll(prevHidden);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Could not clear chat. Please try again.'),
          ),
        );
      }
    }
  }

  void _showDeleteChoices(Map<String, dynamic> m, bool mine) {
    final id = m['id']?.toString() ?? '';
    final canUnsend = mine && _canUnsend(m);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete message?'),
        content: Text(
          canUnsend
              ? 'You can delete this message just for you, or unsend it for everyone.'
              : 'This will remove the message from your view only.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _deleteForMe(id);
            },
            child: const Text('Delete for me'),
          ),
          if (canUnsend)
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
                foregroundColor: Theme.of(ctx).colorScheme.onError,
              ),
              onPressed: () {
                Navigator.pop(ctx);
                _unsendForEveryone(id);
              },
              child: const Text('Unsend for everyone'),
            ),
        ],
      ),
    );
  }

  Future<void> _retryFailedOptimistic(Map<String, dynamic> m) async {
    final id = m['id']?.toString() ?? const Uuid().v4();
    final body = m['body']?.toString() ?? '';
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null || body.isEmpty) return;
    setState(() {
      _optimisticMessages.removeWhere((o) => o['id'] == id);
      _optimisticMessages.add({
        ...m,
        'id': id,
        '_local_status': 'sending',
      });
    });
    try {
      await Supabase.instance.client.from('friend_chat_messages').upsert(
        {'id': id, 'sender': me, 'recipient': widget.friendId, 'body': body},
        onConflict: 'id',
        ignoreDuplicates: true,
      );
      if (!mounted) return;
      if (pendingId == id) {
        pendingBody = pendingId = null;
      }
      _fetchMessages(me, friendThreadId(me, widget.friendId));
    } catch (_) {
      if (!mounted) return;
      setState(() {
        for (var i = 0; i < _optimisticMessages.length; i++) {
          if (_optimisticMessages[i]['id'] == id) {
            _optimisticMessages[i] = {
              ..._optimisticMessages[i],
              '_local_status': 'failed',
            };
          }
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('Still could not send. Tap to retry or discard.'),
        ),
      );
    }
  }

  void _showFailedMessageOptions(Map<String, dynamic> m) {
    final id = m['id']?.toString();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.refresh_rounded),
              title: const Text('Retry sending'),
              onTap: () {
                Navigator.pop(ctx);
                _retryFailedOptimistic(m);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                'Discard message',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () {
                Navigator.pop(ctx);
                setState(() {
                  _optimisticMessages.removeWhere((o) => o['id']?.toString() == id);
                  if (pendingId == id) {
                    pendingBody = pendingId = null;
                  }
                });
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> send() async {
    if (_editingMessageId != null) {
      await _commitEdit();
      return;
    }
    final body=input.text.trim();
    final me=Supabase.instance.client.auth.currentUser?.id;
    if (body.isEmpty || me == null || sending) return;
    if (body.length > 2000) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Message is too long (maximum 2,000 characters).'),
        ),
      );
      return;
    }
    final msgId = (pendingBody == body && pendingId != null)
        ? pendingId!
        : const Uuid().v4();
    pendingBody = body;
    pendingId = msgId;
    final optimistic = <String, dynamic>{
      'id': msgId,
      'sender': me,
      'recipient': widget.friendId,
      'body': body,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      if (_disappearSeconds > 0)
        'expires_at': DateTime.now()
            .toUtc()
            .add(Duration(seconds: _disappearSeconds))
            .toIso8601String(),
      '_local_status': 'sending',
    };
    setState(() {
      sending = true;
      input.clear();
      _optimisticMessages.removeWhere((o) => o['id'] == msgId);
      _optimisticMessages.add(optimistic);
    });
    try {
      await Supabase.instance.client.from('friend_chat_messages').upsert(
        {'id': msgId, 'sender': me, 'recipient': widget.friendId, 'body': body},
        onConflict: 'id',
        ignoreDuplicates: true,
      );
      if (!mounted) return;
      pendingBody = pendingId = null;
      _fetchMessages(me, friendThreadId(me, widget.friendId));
    } catch (_) {
      if (!mounted) return;
      setState(() {
        for (var i = 0; i < _optimisticMessages.length; i++) {
          if (_optimisticMessages[i]['id'] == msgId) {
            _optimisticMessages[i] = {
              ..._optimisticMessages[i],
              '_local_status': 'failed',
            };
          }
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Message could not be sent. Tap to retry.')),
      );
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }
  String _formatDisappearLabel(int seconds) => switch (seconds) {
        86400 => '24 hours',
        604800 => '7 days',
        7776000 => '90 days',
        _ => 'Off',
      };

  Future<void> _openThemePicker() async {
    final chosen = await showChatThemePickerSheet(
      context: context,
      friendId: widget.friendId,
      friendName: widget.name,
      current: _chatTheme,
    );
    if (chosen != null && mounted) {
      setState(() => _chatTheme = chosen);
    }
  }

  Future<void> _openDisappearPicker() async {
    const options = <(int, String, String)>[
      (0, 'Off', 'Messages stay until cleared or deleted'),
      (86400, '24 hours', 'New messages disappear after 1 day'),
      (604800, '7 days', 'New messages disappear after 1 week'),
      (7776000, '90 days', 'New messages disappear after 90 days'),
    ];
    final selected = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Disappearing messages',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
              const SizedBox(height: 4),
              Text(
                'Applies to new messages sent by either of you.',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              for (final (secs, label, desc) in options)
                ListTile(
                  leading: Icon(
                    _disappearSeconds == secs
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    color: _disappearSeconds == secs
                        ? Theme.of(ctx).colorScheme.primary
                        : null,
                  ),
                  title: Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
                  onTap: () => Navigator.pop(ctx, secs),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null || selected == _disappearSeconds || !mounted) return;
    final prev = _disappearSeconds;
    setState(() => _disappearSeconds = selected);
    try {
      await Supabase.instance.client.rpc(
        'friend_chat_set_disappear_timer',
        params: {'other': widget.friendId, 'p_seconds': selected},
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(
              selected == 0
                  ? 'Disappearing messages turned off'
                  : 'New messages will disappear after ${_formatDisappearLabel(selected)}',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _disappearSeconds = prev);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Could not update disappearing messages timer.'),
          ),
        );
      }
    }
  }

  Future<void> _toggleMute() async {
    final prev = _isMuted;
    final next = !prev;
    setState(() => _isMuted = next);
    await ChatLocalPreferences.setFriendMuted(widget.friendId, next);
    var syncedServer = false;
    try {
      await Supabase.instance.client.rpc(
        'friend_set_chat_muted',
        params: {'other': widget.friendId, 'p_muted': next},
      );
      syncedServer = true;
    } catch (_) {}
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          next
              ? (syncedServer
                  ? 'Notifications muted for ${widget.name}'
                  : 'Muted in-app alerts for ${widget.name}')
              : 'Notifications unmuted for ${widget.name}',
        ),
      ),
    );
  }

  Future<void> _toggleReadReceipts() async {
    final prev = _myShowReadReceipts;
    final next = !prev;
    setState(() => _myShowReadReceipts = next);
    try {
      await Supabase.instance.client.rpc(
        'friend_set_show_read_receipts',
        params: {'p_enabled': next},
      );
    } catch (_) {
      if (mounted) {
        setState(() => _myShowReadReceipts = prev);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Could not update read receipts setting.'),
          ),
        );
      }
      return;
    }
    try {
      final canSee = await Supabase.instance.client.rpc(
        'friend_can_see_read_receipts',
        params: {'other': widget.friendId},
      );
      if (mounted && canSee is bool) {
        setState(() => _canSeeReadReceipts = canSee);
      }
    } catch (_) {
      if (mounted && !next) {
        setState(() => _canSeeReadReceipts = false);
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          next
              ? 'Read receipts turned on for all chats'
              : 'Read receipts turned off for all chats (mutual)',
        ),
      ),
    );
  }

  Future<void> _exportChat() async {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;
    if (!_hiddenLoaded) {
      await _fetchHiddenAndPrivacy(me);
    }
    final byId = <String, Map<String, dynamic>>{};
    for (final m in _cachedMessages) {
      final id = m['id']?.toString();
      if (id != null && !_hiddenIds.contains(id)) byId[id] = m;
    }
    for (final m in _latestStreamRows) {
      final id = m['id']?.toString();
      if (id != null && !_hiddenIds.contains(id)) byId[id] = m;
    }
    final nowUtc = DateTime.now().toUtc();
    final rows = byId.values.where((m) {
      if (m['deleted_at'] != null) return false;
      final expRaw = m['expires_at']?.toString();
      if (expRaw != null && expRaw.isNotEmpty) {
        final exp = DateTime.tryParse(expRaw);
        if (exp != null && !exp.toUtc().isAfter(nowUtc)) return false;
      }
      return (m['sender'] == me && m['recipient'] == widget.friendId) ||
          (m['sender'] == widget.friendId && m['recipient'] == me);
    }).toList()
      ..sort((a, b) {
        final ea = DateTime.tryParse(a['created_at']?.toString() ?? '')?.millisecondsSinceEpoch ?? 0;
        final eb = DateTime.tryParse(b['created_at']?.toString() ?? '')?.millisecondsSinceEpoch ?? 0;
        return ea.compareTo(eb);
      });

    if (rows.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('No messages to export.'),
          ),
        );
      }
      return;
    }

    final buf = StringBuffer()
      ..writeln('PageClock Chat with ${widget.name}')
      ..writeln('Exported ${DateTime.now().toLocal().toIso8601String()}')
      ..writeln('---');
    for (final m in rows) {
      final who = m['sender'] == me ? 'You' : widget.name;
      final ts = DateTime.tryParse(m['created_at']?.toString() ?? '')?.toLocal();
      final when = ts == null
          ? ''
          : '${ts.year}-${ts.month.toString().padLeft(2, '0')}-${ts.day.toString().padLeft(2, '0')} '
              '${ts.hour.toString().padLeft(2, '0')}:${ts.minute.toString().padLeft(2, '0')}';
      final edited = m['edited_at'] != null ? ' (edited)' : '';
      buf.writeln('[$when] $who: ${m['body'] ?? ''}$edited');
    }
    final text = buf.toString();
    try {
      await Share.share(text, subject: 'PageClock chat with ${widget.name}');
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Chat transcript copied to clipboard'),
          ),
        );
      }
    }
  }

  Future<void> _openSafeUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('Could not open link'),
          ),
        );
      }
    }
  }

  static final RegExp _urlRegex = RegExp(r'https?://[^\s<>]+');

  Widget _buildMessageBody(String body, TextStyle baseStyle, Color linkColor) {
    final matches = _urlRegex.allMatches(body).toList();
    if (matches.isEmpty) {
      return Text(body, style: baseStyle);
    }
    return _LinkableMessageText(
      body: body,
      matches: matches,
      baseStyle: baseStyle,
      linkColor: linkColor,
      onOpenUrl: _openSafeUrl,
    );
  }

  void _scheduleNextExpiry(List<Map<String, dynamic>> messages, DateTime nowUtc) {
    DateTime? soonest;
    for (final m in messages) {
      final raw = m['expires_at']?.toString();
      if (raw == null || raw.isEmpty) continue;
      final dt = DateTime.tryParse(raw)?.toUtc();
      if (dt != null && dt.isAfter(nowUtc)) {
        if (soonest == null || dt.isBefore(soonest)) soonest = dt;
      }
    }
    if (soonest == _nextExpiryUtc) return;
    _nextExpiryUtc = soonest;
    _expiryTimer?.cancel();
    if (soonest == null) return;
    final delay = soonest.difference(nowUtc) + const Duration(milliseconds: 250);
    final safeDelay = delay > const Duration(hours: 24)
        ? const Duration(hours: 24)
        : (delay.isNegative ? const Duration(milliseconds: 250) : delay);
    _expiryTimer = Timer(safeDelay, () {
      _nextExpiryUtc = null;
      if (mounted) setState(() {});
    });
  }

  @override Widget build(BuildContext context) {
    final me=Supabase.instance.client.auth.currentUser?.id;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final outBg = _chatTheme.resolveOutgoing(theme);
    final outFg = _chatTheme.resolveOnOutgoing(theme);
    final inBg = _chatTheme.resolveIncoming(theme);
    final inFg = _chatTheme.resolveOnIncoming(theme);
    final inIsDark =
        ThemeData.estimateBrightnessForColor(inBg) == Brightness.dark;
    final outLink = outFg;
    final inLink = inIsDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
    final onlineGreen = theme.brightness == Brightness.dark
        ? const Color(0xFF3FB950)
        : const Color(0xFF1A7F37);
    final hasAvatar = widget.avatarUrl != null && widget.avatarUrl!.startsWith('https://');
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: widget.onClose == null
            ? null
            : IconButton(
                tooltip: 'Close conversation',
                onPressed: widget.onClose,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
        titleSpacing: widget.onClose == null ? 16 : 0,
        title: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => openFriendProfile(context, widget.friendId, fromChat: true),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
            child: Row(
              children: [
                IgnorePointer(
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      CircleAvatar(
                        radius: 19,
                        backgroundColor: colors.primaryContainer,
                        child: hasAvatar
                            ? ClipOval(
                                child: Image.network(
                                  widget.avatarUrl!,
                                  width: 38,
                                  height: 38,
                                  fit: BoxFit.cover,
                                  webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                                  errorBuilder: (_, __, ___) => Text(
                                    _initials(widget.name),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w900,
                                      color: colors.onPrimaryContainer,
                                    ),
                                  ),
                                ),
                              )
                            : Text(
                                _initials(widget.name),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w900,
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                      ),
                      if (widget.isOnline)
                        Positioned(
                          right: -1,
                          bottom: -1,
                          child: Container(
                            width: 11,
                            height: 11,
                            decoration: BoxDecoration(
                              color: onlineGreen,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colors.surface,
                                width: 2,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                      ),
                      Row(
                        children: [
                          if (widget.isOnline && !_peerTyping) ...[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: onlineGreen,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              _peerTyping
                                  ? 'typing…'
                                  : widget.isOnline
                                      ? 'Online'
                                      : 'Offline or hidden',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontStyle: _peerTyping ? FontStyle.italic : FontStyle.normal,
                                fontWeight: (_peerTyping || widget.isOnline)
                                    ? FontWeight.w700
                                    : FontWeight.w400,
                                color: _peerTyping
                                    ? colors.primary
                                    : widget.isOnline
                                        ? onlineGreen
                                        : colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Audio call',
            onPressed: () => openAudioCallScreen(
              context,
              peerId: widget.friendId,
              peerName: widget.name,
              peerAvatarUrl: widget.avatarUrl,
            ),
            icon: const Icon(Icons.call_rounded),
          ),
          PopupMenuButton<String>(
            tooltip: 'More options',
            icon: const Icon(Icons.more_vert_rounded),
            onSelected: (value) {
              if (value == 'search') {
                setState(() {
                  _searching = !_searching;
                  if (!_searching) {
                    _searchCtrl.clear();
                    _searchQuery = '';
                  }
                });
              } else if (value == 'theme') {
                _openThemePicker();
              } else if (value == 'disappear') {
                _openDisappearPicker();
              } else if (value == 'mute') {
                _toggleMute();
              } else if (value == 'receipts') {
                _toggleReadReceipts();
              } else if (value == 'export') {
                _exportChat();
              } else if (value == 'refresh') {
                final uid = Supabase.instance.client.auth.currentUser?.id;
                if (uid != null) {
                  setState(() => _initialLoading = _cachedMessages.isEmpty);
                  _fetchMessages(uid, friendThreadId(uid, widget.friendId));
                }
              } else if (value == 'profile') {
                openFriendProfile(context, widget.friendId, fromChat: true);
              } else if (value == 'clear') {
                _confirmClearChat();
              }
            },
            itemBuilder: (ctx) => [
              const PopupMenuItem<String>(
                value: 'search',
                child: Row(
                  children: [
                    Icon(Icons.search_rounded, size: 19),
                    SizedBox(width: 10),
                    Text('Search messages'),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'theme',
                child: Row(
                  children: [
                    Icon(Icons.palette_outlined, size: 19),
                    SizedBox(width: 10),
                    Text('Chat theme'),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'disappear',
                child: Row(
                  children: [
                    const Icon(Icons.timer_outlined, size: 19),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _disappearSeconds > 0
                            ? 'Disappearing (${_formatDisappearLabel(_disappearSeconds)})'
                            : 'Disappearing messages',
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'mute',
                child: Row(
                  children: [
                    Icon(
                      _isMuted
                          ? Icons.notifications_active_outlined
                          : Icons.notifications_off_outlined,
                      size: 19,
                    ),
                    const SizedBox(width: 10),
                    Text(_isMuted ? 'Unmute notifications' : 'Mute notifications'),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'receipts',
                child: Row(
                  children: [
                    Icon(
                      _myShowReadReceipts
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 19,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      _myShowReadReceipts
                          ? 'Hide read receipts (all)'
                          : 'Show read receipts (all)',
                    ),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'export',
                child: Row(
                  children: [
                    Icon(Icons.ios_share_rounded, size: 19),
                    SizedBox(width: 10),
                    Text('Export chat (TXT)'),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem<String>(
                value: 'refresh',
                child: Row(
                  children: [
                    Icon(Icons.refresh_rounded, size: 19),
                    SizedBox(width: 10),
                    Text('Refresh messages'),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'profile',
                child: Row(
                  children: [
                    Icon(Icons.info_outline_rounded, size: 19),
                    SizedBox(width: 10),
                    Text('View profile'),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              PopupMenuItem<String>(
                value: 'clear',
                child: Row(
                  children: [
                    Icon(
                      Icons.delete_sweep_rounded,
                      size: 19,
                      color: Theme.of(ctx).colorScheme.error,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      'Clear chat',
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(children: [
        const Divider(height: 1),
        if (_searching)
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
            color: colors.surfaceContainerLow,
            child: Row(
              children: [
                Icon(Icons.search_rounded, size: 19, color: colors.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'Search in conversation…',
                      border: InputBorder.none,
                      isDense: true,
                    ),
                  ),
                ),
                if (_searchQuery.isNotEmpty)
                  IconButton(
                    tooltip: 'Clear search',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _searchCtrl.clear(),
                    icon: const Icon(Icons.clear_rounded, size: 18),
                  ),
                IconButton(
                  tooltip: 'Close search',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() {
                    _searching = false;
                    _searchCtrl.clear();
                    _searchQuery = '';
                  }),
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
        if (_disappearSeconds > 0)
          Material(
            color: colors.secondaryContainer.withValues(alpha: 0.72),
            child: InkWell(
              onTap: _openDisappearPicker,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.timer_outlined,
                      size: 14,
                      color: colors.onSecondaryContainer,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Disappearing messages: ${_formatDisappearLabel(_disappearSeconds)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: ChatWallpaperBackground(
            preset: _chatTheme,
            child: me == null
              ? const Center(child: Text('Sign in to chat'))
              : StreamBuilder<List<Map<String, dynamic>>>(
                  stream: messagesStream,
                  builder: (context, snapshot) {
                    // Merge REST snapshot + Realtime stream + optimistic outbox so
                    // updates/deletes reflect immediately while pending bubbles show clock icons.
                    final byId = <String, Map<String, dynamic>>{};
                    for (final m in _cachedMessages) {
                      final id = m['id']?.toString();
                      if (id != null && !_hiddenIds.contains(id)) byId[id] = m;
                    }
                    if (snapshot.hasData) {
                      _latestStreamRows = snapshot.data!;
                      _markReadForMessages(snapshot.data!);
                      for (final m in snapshot.data!) {
                        final id = m['id']?.toString();
                        if (id != null && !_hiddenIds.contains(id)) {
                          // Stream wins over cached row so edits/unsends/receipts update live.
                          byId[id] = m;
                        }
                      }
                    }
                    for (final opt in _optimisticMessages) {
                      final id = opt['id']?.toString();
                      if (id != null && !byId.containsKey(id) && !_hiddenIds.contains(id)) {
                        byId[id] = opt;
                      }
                    }
                    int msgEpoch(Map<String, dynamic> m) =>
                        DateTime.tryParse(m['created_at']?.toString() ?? '')
                            ?.toUtc()
                            .millisecondsSinceEpoch ??
                        0;
                    final nowUtc = DateTime.now().toUtc();
                    final needle = _searchQuery.toLowerCase();
                    final messages = byId.values
                        .where((m) {
                          if (!((m['sender'] == me && m['recipient'] == widget.friendId) ||
                              (m['sender'] == widget.friendId && m['recipient'] == me))) {
                            return false;
                          }
                          final expRaw = m['expires_at']?.toString();
                          if (expRaw != null && expRaw.isNotEmpty) {
                            final exp = DateTime.tryParse(expRaw);
                            if (exp != null && !exp.toUtc().isAfter(nowUtc)) {
                              return false;
                            }
                          }
                          if (needle.isNotEmpty) {
                            if (m['deleted_at'] != null) return false;
                            final body = m['body']?.toString().toLowerCase() ?? '';
                            if (!body.contains(needle)) return false;
                          }
                          return true;
                        })
                        .toList()
                      ..sort((a, b) {
                        final cmp = msgEpoch(b).compareTo(msgEpoch(a));
                        if (cmp != 0) return cmp;
                        return (b['id']?.toString() ?? '')
                            .compareTo(a['id']?.toString() ?? '');
                      });

                    // Instagram-style mini seen avatar dot appears ONLY on the newest
                    // outgoing non-deleted message read by the peer (no blue ticks!).
                    String? latestSeenOutgoingId;
                    if (_canSeeReadReceipts && needle.isEmpty) {
                      for (final m in messages) {
                        if (m['sender'] == me &&
                            m['deleted_at'] == null &&
                            m['_local_status'] == null &&
                            m['read_at'] != null) {
                          latestSeenOutgoingId = m['id']?.toString();
                          break;
                        }
                      }
                    }

                    _scheduleNextExpiry(messages, nowUtc);
                    if ((!_hiddenLoaded && _loadError == null) ||
                        (messages.isEmpty &&
                            _initialLoading &&
                            !snapshot.hasData &&
                            !snapshot.hasError)) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (messages.isEmpty &&
                        (_loadError != null ||
                            (snapshot.hasError && _initialLoading))) {
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 24),
                              child: Text(
                                _loadError ?? 'Could not load messages. Tap retry.',
                                style: TextStyle(color: colors.onSurfaceVariant),
                                textAlign: TextAlign.center,
                              ),
                            ),
                            const SizedBox(height: 8),
                            TextButton(
                              onPressed: () => setState(() {
                                _initialLoading = _cachedMessages.isEmpty;
                                _loadError = null;
                                connect();
                              }),
                              child: const Text('Chat unavailable · Retry'),
                            ),
                          ],
                        ),
                      );
                    }
                    if (messages.isEmpty && needle.isNotEmpty) {
                      return Center(
                        child: Text(
                          'No messages match "$_searchQuery"',
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      );
                    }
                    if (messages.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircleAvatar(
                              radius: 30,
                              backgroundColor: colors.primaryContainer,
                              child: hasAvatar
                                  ? ClipOval(
                                      child: Image.network(
                                        widget.avatarUrl!,
                                        width: 60,
                                        height: 60,
                                        fit: BoxFit.cover,
                                        webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                                        errorBuilder: (_, __, ___) => Text(
                                          _initials(widget.name),
                                          style: TextStyle(
                                            fontSize: 20,
                                            fontWeight: FontWeight.w900,
                                            color: colors.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                                    )
                                  : Text(
                                      _initials(widget.name),
                                      style: TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w900,
                                        color: colors.onPrimaryContainer,
                                      ),
                                    ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'Say hello to ${widget.name}!',
                              style: TextStyle(color: colors.onSurfaceVariant, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      );
                    }
                    return LayoutBuilder(
                      builder: (context, constraints) {
                        final maxBubbleWidth =
                            math.min(520.0, constraints.maxWidth * 0.82);
                        return ListView.builder(
                          reverse: true,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                          itemCount: messages.length,
                          itemBuilder: (context, i) {
                            final m = messages[i], mine = m['sender'] == me;
                            final msgId = m['id']?.toString() ?? '';
                            final isDeleted = m['deleted_at'] != null;
                            final isEdited = !isDeleted && m['edited_at'] != null;
                            final localStatus = m['_local_status']?.toString();
                            final isDelivered = m['delivered_at'] != null;
                            final isSeenSpot = mine &&
                                latestSeenOutgoingId != null &&
                                msgId == latestSeenOutgoingId;
                            final time = _formatTime(m['created_at']?.toString());
                            final currDt = DateTime.tryParse(m['created_at']?.toString() ?? '')?.toLocal();
                            final olderDt = i + 1 < messages.length
                                ? DateTime.tryParse(messages[i + 1]['created_at']?.toString() ?? '')?.toLocal()
                                : null;
                            final showDateChip = currDt != null &&
                                (olderDt == null ||
                                    currDt.year != olderDt.year ||
                                    currDt.month != olderDt.month ||
                                    currDt.day != olderDt.day);

                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (showDateChip)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 10),
                                    child: Center(
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: colors.surfaceContainerHighest,
                                          borderRadius: BorderRadius.circular(12),
                                        ),
                                        child: Text(
                                          _dateLabel(currDt),
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: colors.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                Align(
                                  alignment: mine
                                      ? Alignment.centerRight
                                      : Alignment.centerLeft,
                                  child: ConstrainedBox(
                                    constraints:
                                        BoxConstraints(maxWidth: maxBubbleWidth),
                                    child: GestureDetector(
                                      onLongPress: () => localStatus == 'failed'
                                          ? _showFailedMessageOptions(m)
                                          : _showMessageActions(m, mine),
                                      onTap: localStatus == 'failed'
                                          ? () => _showFailedMessageOptions(m)
                                          : null,
                                      child: Container(
                                        margin: EdgeInsets.only(
                                          top: 3,
                                          bottom: isSeenSpot ? 2 : 3,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                          vertical: 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isDeleted
                                              ? colors.surfaceContainerHighest
                                                  .withValues(alpha: 0.72)
                                              : mine
                                                  ? outBg
                                                  : inBg,
                                          borderRadius: BorderRadius.only(
                                            topLeft: const Radius.circular(18),
                                            topRight: const Radius.circular(18),
                                            bottomLeft:
                                                Radius.circular(mine ? 18 : 4),
                                            bottomRight:
                                                Radius.circular(mine ? 4 : 18),
                                          ),
                                          border: isDeleted
                                              ? Border.all(
                                                  color: colors.outlineVariant,
                                                )
                                              : localStatus == 'failed'
                                                  ? Border.all(
                                                      color: colors.error,
                                                      width: 1.5,
                                                    )
                                                  : null,
                                        ),
                                        child: Column(
                                          crossAxisAlignment: mine
                                              ? CrossAxisAlignment.end
                                              : CrossAxisAlignment.start,
                                          children: [
                                            if (isDeleted)
                                              Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.block_rounded,
                                                    size: 14,
                                                    color: colors.onSurfaceVariant,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Flexible(
                                                    child: Text(
                                                      'This message was deleted',
                                                      style: TextStyle(
                                                        fontSize: 14,
                                                        fontStyle: FontStyle.italic,
                                                        color:
                                                            colors.onSurfaceVariant,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              )
                                            else
                                              _buildMessageBody(
                                                m['body']?.toString() ?? '',
                                                TextStyle(
                                                  fontSize: 15,
                                                  color: mine ? outFg : inFg,
                                                ),
                                                mine ? outLink : inLink,
                                              ),
                                            const SizedBox(height: 3),
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (localStatus == 'failed') ...[
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: colors.errorContainer,
                                                      borderRadius: BorderRadius.circular(8),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        Icon(
                                                          Icons.error_outline_rounded,
                                                          size: 12,
                                                          color: colors.onErrorContainer,
                                                        ),
                                                        const SizedBox(width: 4),
                                                        Text(
                                                          'Tap to retry',
                                                          style: TextStyle(
                                                            fontSize: 10,
                                                            fontWeight: FontWeight.w700,
                                                            color: colors.onErrorContainer,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ] else ...[
                                                  if (isEdited)
                                                    Text(
                                                      'Edited · ',
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        fontStyle: FontStyle.italic,
                                                        color: mine
                                                            ? outFg.withValues(alpha: 0.78)
                                                            : inFg.withValues(alpha: 0.65),
                                                      ),
                                                    ),
                                                  if (time.isNotEmpty)
                                                    Text(
                                                      time,
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        color: isDeleted
                                                            ? colors.onSurfaceVariant
                                                            : mine
                                                                ? outFg.withValues(alpha: 0.8)
                                                                : inFg.withValues(alpha: 0.65),
                                                      ),
                                                    ),
                                                  if (mine && !isDeleted && !isSeenSpot) ...[
                                                    const SizedBox(width: 4),
                                                    Icon(
                                                      localStatus == 'sending'
                                                          ? Icons.schedule_rounded
                                                          : isDelivered
                                                              ? Icons.done_all_rounded
                                                              : Icons.check_rounded,
                                                      size: 13,
                                                      color: outFg.withValues(
                                                        alpha: isDelivered ? 0.92 : 0.74,
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                // Tiny client profile avatar dot = Seen (replaces blue ticks!).
                                if (isSeenSpot)
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 4, bottom: 4),
                                      child: GestureDetector(
                                        onTap: () => _showMessageInfo(m),
                                        child: Tooltip(
                                          message: 'Seen by ${widget.name}',
                                          child: _MiniSeenAvatar(
                                            name: widget.name,
                                            avatarUrl: widget.avatarUrl,
                                            size: 15,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            );
                          },
                        );
                      },
                    );
                  },
                ),
          ),
        ),
        if (_editingMessageId != null)
          Container(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHigh,
              border: Border(
                top: BorderSide(color: colors.outlineVariant),
                left: BorderSide(color: colors.primary, width: 3),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.edit_rounded, size: 16, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Editing message',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: colors.primary,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Cancel edit',
                  visualDensity: VisualDensity.compact,
                  onPressed: _cancelEdit,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: input,
                    maxLength: 2000,
                    maxLengthEnforcement: MaxLengthEnforcement.none,
                    maxLines: 3,
                    minLines: 1,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => send(),
                    decoration: InputDecoration(
                      hintText: _editingMessageId != null
                          ? 'Edit message…'
                          : 'Message ${widget.name}',
                      counterText: '',
                      filled: true,
                      fillColor: colors.surfaceContainerHighest,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Material(
                  color: colors.primary,
                  shape: const CircleBorder(),
                  child: IconButton(
                    tooltip: _editingMessageId != null ? 'Save edit' : 'Send',
                    onPressed: sending ? null : send,
                    icon: Icon(
                      _editingMessageId != null
                          ? Icons.check_rounded
                          : Icons.send_rounded,
                      color: colors.onPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ]),
    );
  }
}

class _LinkableMessageText extends StatefulWidget {
  const _LinkableMessageText({
    required this.body,
    required this.matches,
    required this.baseStyle,
    required this.linkColor,
    required this.onOpenUrl,
  });

  final String body;
  final List<RegExpMatch> matches;
  final TextStyle baseStyle;
  final Color linkColor;
  final ValueChanged<String> onOpenUrl;

  @override
  State<_LinkableMessageText> createState() => _LinkableMessageTextState();
}

class _LinkableMessageTextState extends State<_LinkableMessageText> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();

    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final match in widget.matches) {
      if (match.start > cursor) {
        spans.add(TextSpan(text: widget.body.substring(cursor, match.start)));
      }
      var url = match.group(0)!;
      var trailing = '';
      while (url.isNotEmpty) {
        final last = url[url.length - 1];
        final isTrailingPunct = '.,!?;:'.contains(last) ||
            (last == ')' &&
                ')'.allMatches(url).length > '('.allMatches(url).length) ||
            (last == ']' &&
                ']'.allMatches(url).length > '['.allMatches(url).length);
        if (!isTrailingPunct) break;
        trailing = last + trailing;
        url = url.substring(0, url.length - 1);
      }
      final launchTarget = url;
      if (launchTarget.isNotEmpty) {
        final recognizer = TapGestureRecognizer()
          ..onTap = () => widget.onOpenUrl(launchTarget);
        _recognizers.add(recognizer);
        spans.add(
          TextSpan(
            text: launchTarget,
            recognizer: recognizer,
            style: widget.baseStyle.copyWith(
              color: widget.linkColor,
              decoration: TextDecoration.underline,
              decorationColor: widget.linkColor,
            ),
          ),
        );
      }
      if (trailing.isNotEmpty) {
        spans.add(TextSpan(text: trailing));
      }
      cursor = match.end;
    }
    if (cursor < widget.body.length) {
      spans.add(TextSpan(text: widget.body.substring(cursor)));
    }
    return Text.rich(TextSpan(style: widget.baseStyle, children: spans));
  }
}

class _MiniSeenAvatar extends StatelessWidget {
  const _MiniSeenAvatar({
    required this.name,
    this.avatarUrl,
    this.size = 15,
  });

  final String name;
  final String? avatarUrl;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasAvatar = avatarUrl != null && avatarUrl!.startsWith('https://');
    final initial = _safeAvatarInitials(name);
    final short = initial.isNotEmpty ? initial.characters.first : '?';
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colors.primaryContainer,
        border: Border.all(color: colors.surface, width: 1.2),
      ),
      child: ClipOval(
        child: hasAvatar
            ? Image.network(
                avatarUrl!,
                width: size,
                height: size,
                fit: BoxFit.cover,
                webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                errorBuilder: (_, __, ___) => Center(
                  child: Text(
                    short,
                    style: TextStyle(
                      fontSize: size * 0.56,
                      fontWeight: FontWeight.w900,
                      color: colors.onPrimaryContainer,
                      height: 1,
                    ),
                  ),
                ),
              )
            : Center(
                child: Text(
                  short,
                  style: TextStyle(
                    fontSize: size * 0.56,
                    fontWeight: FontWeight.w900,
                    color: colors.onPrimaryContainer,
                    height: 1,
                  ),
                ),
              ),
      ),
    );
  }
}
