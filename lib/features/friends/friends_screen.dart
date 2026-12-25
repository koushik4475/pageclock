import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../calls/audio_call_screen.dart';
import '../calls/call_service.dart';
import 'friend_unread_provider.dart';
import 'friends_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Friends are opt-in. Users can search by exact Client ID or (when enabled) display name.
class FriendsScreen extends StatefulWidget {
  const FriendsScreen({super.key});
  @override
  State<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends State<FriendsScreen> {
  final client = Supabase.instance.client;
  final search = TextEditingController();
  Map<String, dynamic>? self;
  List<Map<String, dynamic>> searchResults = [];
  bool searching = false;
  String? searchError;
  Timer? _searchDebounce;
  int _searchSeq = 0;
  List<Map<String, dynamic>> links = [];
  List<Map<String, dynamic>> requestRows = [];
  bool requestsFromRpc = false;
  Map<String, Map<String, dynamic>> profiles = {};
  bool busy = true;
  bool showOnline = true;
  bool discoverableByName = true;
  bool _savingShowOnline = false;
  bool _savingDiscoverable = false;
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

  Future<void> _pulse() async {
    if (client.auth.currentUser == null) return;
    try { await client.rpc('friend_heartbeat',params:{'visible':showOnline}); } catch (_) { /* offline */ }
  }

  Future<void> _setShowOnline(bool value) async {
    setState(() {
      showOnline = value;
      _savingShowOnline = true;
    });
    try {
      await _pulse();
    } finally {
      _savingShowOnline = false;
    }
  }

  Future<void> _load() async {
    if (client.auth.currentUser == null) {
      if (mounted) setState(() { busy = false; error = 'Sign in to use Friends.'; });
      return;
    }
    if (loading) return;
    loading = true;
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
    } finally { loading = false; }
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
      });
      return;
    }
    if (!isCode && raw.length < 2) {
      setState(() {
        searching = false;
        searchResults = [];
        searchError = 'Enter at least 2 characters or a Client ID like PC-ABCD2345.';
      });
      return;
    }

    setState(() {
      searching = true;
      searchError = null;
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
        searchError = matches.isEmpty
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
          searchError = matches.isEmpty
              ? 'No account found with that Client ID.'
              : null;
        });
      } catch (_) {
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          searching = false;
          searchResults = [];
          searchError = 'Search failed. Try again.';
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
    } catch (_) {
      if (mounted) {
        setState(() => searchError = 'Could not send request. It may already exist.');
      }
    } finally {
      _pendingActionIds.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _setDiscoverableByName(bool value) async {
    final prev = discoverableByName;
    setState(() {
      discoverableByName = value;
      _savingDiscoverable = true;
    });
    try {
      await client.rpc('friend_discoverability_update', params: {'discoverable': value});
    } catch (_) {
      if (!mounted) return;
      setState(() => discoverableByName = prev);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update discoverability setting')),
      );
    } finally {
      _savingDiscoverable = false;
    }
  }

  Future<bool> _respond(String other, bool accept) async {
    final key = 'resp:$other';
    if (!_pendingActionIds.add(key)) return false;
    if (mounted) setState(() {});
    try {
      await client.rpc('friend_respond', params: {'other': other, 'accept': accept});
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF161B22) : null,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: isDark
              ? const BorderSide(color: Color(0xFF21262D))
              : BorderSide.none,
        ),
        title: const Text('Remove friend?'),
        content: const Text('You will no longer be able to message each other.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Remove')),
        ],
      ),
    );
    if (confirmed != true) return;
    try { await client.rpc('friend_remove',params:{'other':other}); await _load(); }
    catch (_) { if(mounted)setState(()=>error='Could not remove friend.'); }
  }

  Future<void> _setPresenceForFriend(String other, bool visible) async {
    try {
      if (visible) {
        await client.from('friend_presence_exclusions').delete().eq('owner_id', self!['user_id']).eq('hidden_from', other);
      } else {
        await client.from('friend_presence_exclusions').insert({'owner_id':self!['user_id'],'hidden_from':other});
      }
      if (mounted) setState(() { if (visible) { hiddenPresence.remove(other); } else { hiddenPresence.add(other); } });
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Could not update friend visibility')));
    }
  }

  Future<void> _saveFocus() async {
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
    return !diff.isNegative && diff < const Duration(seconds: 150);
  }

  String _avatarInitials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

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
    final yesterday = DateTime(now.year, now.month, now.day).subtract(const Duration(days: 1));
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF0D1117) : Theme.of(context).scaffoldBackgroundColor;
    final surface = isDark ? const Color(0xFF161B22) : Theme.of(context).colorScheme.surfaceContainerLow;
    final hairline = isDark ? const Color(0xFF21262D) : Theme.of(context).colorScheme.outlineVariant;
    final textPrimary = isDark ? const Color(0xFFE6EDF3) : Theme.of(context).colorScheme.onSurface;
    final muted = isDark ? const Color(0xFF8B949E) : Theme.of(context).colorScheme.onSurfaceVariant;
    const onlineGreen = Color(0xFF3FB950);
    const accent = Color(0xFF2F81F7);

    final pendingLinks = requestsFromRpc
        ? requestRows
        : links.where((r) => r['status'] == 'pending').toList();
    final incomingCount = pendingLinks.where((r) => r['requester'] != myId).length;
    final unreadState = (() {
      try {
        return ProviderScope.containerOf(context, listen: false)
            .read(friendUnreadProvider);
      } catch (_) {
        return const FriendUnreadState();
      }
    })();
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
                    color: selected ? (isDark ? const Color(0xFF21262D) : Theme.of(context).colorScheme.surface) : Colors.transparent,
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
                      backgroundColor: accent.withOpacity(.14),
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
              child: Text(searchError!, style: TextStyle(fontSize: 12, color: muted)),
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
                          child: const Text(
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
                            backgroundColor: onlineGreen,
                            foregroundColor: Colors.white,
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: const Text('Accept', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                        );
                      } else if (status == 'blocked') {
                        trailing = const SizedBox.shrink();
                      } else {
                        final busyAction = _pendingActionIds.contains('add:$code');
                        trailing = FilledButton(
                          onPressed: (code.isEmpty || busyAction) ? null : () => _requestByCode(code),
                          style: FilledButton.styleFrom(
                            backgroundColor: accent,
                            foregroundColor: Colors.white,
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
                                  child: Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      CircleAvatar(
                                        radius: 19,
                                        backgroundColor: isDark ? const Color(0xFF21262D) : Theme.of(context).colorScheme.primaryContainer,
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
                                                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: textPrimary),
                                                  ),
                                                ),
                                              )
                                            : Text(
                                                _avatarInitials(name),
                                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: textPrimary),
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
                                const SizedBox(width: 11),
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
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: online ? onlineGreen : muted,
                                          fontWeight: online ? FontWeight.w600 : FontWeight.w400,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Consumer(
                                  builder: (context, ref, _) {
                                    final count = ref.watch(friendUnreadProvider).unreadFor(other);
                                    if (count <= 0) return const SizedBox.shrink();
                                    return Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFFF7A18),
                                          borderRadius: BorderRadius.circular(10),
                                        ),
                                        alignment: Alignment.center,
                                        child: Text(
                                          count > 99 ? '99+' : '$count',
                                          style: const TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            color: Colors.white,
                                            height: 1.0,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                                IconButton(
                                  tooltip: 'View profile',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(Icons.person_outline_rounded, size: 18, color: muted),
                                  onPressed: () => openFriendProfile(context, other),
                                ),
                                IconButton(
                                  tooltip: isHidden ? 'Show activity to friend' : 'Hide activity from friend',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    isHidden ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                                    size: 18,
                                    color: muted,
                                  ),
                                  onPressed: () => _setPresenceForFriend(other, isHidden),
                                ),
                                IconButton(
                                  tooltip: 'Remove friend',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(Icons.close_rounded, size: 18, color: muted),
                                  onPressed: () => _removeFriend(other),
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
                            backgroundColor: onlineGreen,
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
                                      Text(
                                        timeLabel,
                                        style: TextStyle(fontSize: 11, color: muted),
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
                      leading: const Icon(Icons.ring_volume_rounded, size: 20, color: Color(0xFFFF7A18)),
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
                    onPressed: _saveFocus,
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: Colors.white,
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
            onPressed: () {
              setState(() => busy = true);
              _load();
            },
            icon: Icon(Icons.refresh_rounded, size: 20, color: muted),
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
                      child: Text(error!, style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.error)),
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
void openFriendProfile(BuildContext context, String friendId) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => FriendProfileScreen(friendId: friendId),
  ));
}

class FriendProfileScreen extends StatefulWidget {
  const FriendProfileScreen({super.key, required this.friendId});
  final String friendId;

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
    if (!age.isNegative && age < const Duration(seconds: 100)) return 'Online';
    // Never reveal a precise timestamp unless the user opted into presence.
    final local = TimeOfDay.fromDateTime(seen.toLocal()).format(context);
    return 'Last seen ${MaterialLocalizations.of(context).formatMediumDate(seen.toLocal())} at $local';
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF131F24) : theme.scaffoldBackgroundColor;
    final cardBorder = isDark ? const Color(0xFF37464F) : theme.colorScheme.outline;
    final muted = isDark ? const Color(0xFF9FB2BC) : theme.colorScheme.onSurfaceVariant;
    final textPrimary = isDark ? Colors.white : theme.colorScheme.onSurface;
    const accentBlue = Color(0xFF49C0F8);
    const heroBlue = Color(0xFF1C75BC);

    return Scaffold(
      backgroundColor: bg,
      body: FutureBuilder<Map<String, dynamic>?>(
        future: profile,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || snapshot.data == null) {
            return SafeArea(
              child: Center(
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
                    // ── Top Hero Banner ────────────────────────────────
                    Container(
                      width: double.infinity,
                      height: 210,
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF2166C2), heroBlue],
                        ),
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
                                icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                              ),
                            ),
                            Positioned(
                              right: 8,
                              top: 6,
                              child: IconButton(
                                tooltip: 'Refresh profile',
                                onPressed: () => setState(_reload),
                                icon: const Icon(Icons.refresh_rounded, color: Colors.white),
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
                                        color: Colors.white.withOpacity(.18),
                                        border: Border.all(color: Colors.white, width: 4),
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
                                                    style: const TextStyle(
                                                      fontSize: 36,
                                                      fontWeight: FontWeight.w900,
                                                      color: Colors.white,
                                                    ),
                                                  ),
                                                ),
                                              )
                                            : Center(
                                                child: Text(
                                                  _initials(name),
                                                  style: const TextStyle(
                                                    fontSize: 36,
                                                    fontWeight: FontWeight.w900,
                                                    color: Colors.white,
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
                                            color: const Color(0xFF58CC02),
                                            shape: BoxShape.circle,
                                            border: Border.all(color: Colors.white, width: 3),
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
                                color: isOnline ? const Color(0xFF58CC02) : muted,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  activity,
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: isOnline ? const Color(0xFF58CC02) : muted,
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
                                style: const TextStyle(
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
                                  onPressed: () => Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (_) => FriendChatScreen(
                                        friendId: widget.friendId,
                                        name: name,
                                        avatarUrl: hasAvatar ? avatarUrl : null,
                                        isOnline: isOnline,
                                        onClose: () => Navigator.of(context).maybePop(),
                                      ),
                                    ),
                                  ),
                                  icon: const Icon(Icons.chat_bubble_outline_rounded, color: accentBlue),
                                  label: const Text(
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
                                child: const Icon(Icons.ios_share_rounded, color: accentBlue),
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
                                  iconColor: const Color(0xFF49C0F8),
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
                                  color: const Color(0xFF2B70C9),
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
                                  color: const Color(0xFFCE82FF),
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
                                  color: const Color(0xFFFF4B4B),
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
                color: const Color(0xFF49C0F8),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                badge!,
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF131F24),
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
            width: 68,
            height: 82,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(14),
              boxShadow: [
                BoxShadow(
                  color: color.withOpacity(.35),
                  offset: const Offset(0, 4),
                  blurRadius: 0,
                ),
              ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: iconColor, size: 32),
                const SizedBox(height: 6),
                Text(
                  'LEVEL $level',
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF131F24),
                    letterSpacing: 0.4,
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
class _FriendChatScreenState extends State<FriendChatScreen> {
  final input=TextEditingController();
  bool sending=false;
  bool _initialLoading = true;
  String? _loadError;
  String? pendingBody, pendingId;
  List<Map<String, dynamic>> _cachedMessages = [];
  Stream<List<Map<String,dynamic>>>? messagesStream;
  @override void initState() {
    super.initState();
    connect();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        final notifier = ProviderScope.containerOf(context, listen: false)
            .read(friendUnreadProvider.notifier);
        notifier.setActiveFriend(widget.friendId);
        notifier.markRead(widget.friendId);
      } catch (_) {}
    });
  }
  void connect() {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;
    final threadId = friendThreadId(me, widget.friendId);
    _fetchMessages(me, threadId);
    messagesStream = Supabase.instance.client.from('friend_chat_messages')
        .stream(primaryKey:['id']).eq('thread_id', threadId)
        .order('created_at',ascending:false).limit(200);
  }

  Future<void> _fetchMessages(String me, String threadId) async {
    try {
      final rows = await Supabase.instance.client
          .from('friend_chat_messages')
          .select('id,sender,recipient,body,created_at,thread_id')
          .eq('thread_id', threadId)
          .order('created_at', ascending: false)
          .limit(200);
      if (!mounted) return;
      final list = (rows as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _cachedMessages = list;
        _initialLoading = false;
        _loadError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _initialLoading = false;
        _loadError = 'Could not load messages. Tap refresh to retry.';
      });
    }
  }
  @override void dispose(){
    try {
      ProviderScope.containerOf(context, listen: false)
          .read(friendUnreadProvider.notifier)
          .setActiveFriend(null);
    } catch (_) {}
    input.dispose();
    super.dispose();
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  String _formatTime(String? raw) {
    final dt = DateTime.tryParse(raw ?? '');
    if (dt == null) return '';
    return TimeOfDay.fromDateTime(dt.toLocal()).format(context);
  }

  Future<void> send() async {
    final body=input.text.trim();
    final me=Supabase.instance.client.auth.currentUser?.id;
    if(body.isEmpty || body.length>2000 || me==null || sending)return;
    setState(()=>sending=true);
    try {
      if (pendingBody != body || pendingId == null) {
        pendingBody = body;
        pendingId = const Uuid().v4();
      }
      await Supabase.instance.client.from('friend_chat_messages').upsert(
        {'id':pendingId,'sender':me,'recipient':widget.friendId,'body':body},
        onConflict:'id',ignoreDuplicates:true);
      if (!mounted) return;
      if (input.text.trim() == body) input.clear();
      pendingBody = pendingId = null;
      _fetchMessages(me, friendThreadId(me, widget.friendId));
    } catch (_) {
      if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Message could not be sent.')));
    } finally {if(mounted)setState(()=>sending=false);}
  }
  @override Widget build(BuildContext context) {
    final me=Supabase.instance.client.auth.currentUser?.id;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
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
          onTap: () => openFriendProfile(context, widget.friendId),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
            child: Row(
              children: [
                Stack(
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
                            color: const Color(0xFF58CC02),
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
                          if (widget.isOnline) ...[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: const BoxDecoration(
                                color: Color(0xFF58CC02),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Text(
                            widget.isOnline ? 'Online' : 'Offline or hidden',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: widget.isOnline ? FontWeight.w700 : FontWeight.w400,
                              color: widget.isOnline ? const Color(0xFF58CC02) : colors.onSurfaceVariant,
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
          IconButton(
            tooltip: 'Refresh messages',
            onPressed: () {
              final uid = Supabase.instance.client.auth.currentUser?.id;
              if (uid != null) {
                setState(() => _initialLoading = _cachedMessages.isEmpty);
                _fetchMessages(uid, friendThreadId(uid, widget.friendId));
              }
            },
            icon: const Icon(Icons.refresh_rounded),
          ),
          IconButton(
            tooltip: 'View profile',
            onPressed: () => openFriendProfile(context, widget.friendId),
            icon: const Icon(Icons.info_outline_rounded),
          ),
        ],
      ),
      body: Column(children: [
        const Divider(height: 1),
        Expanded(
          child: me == null
              ? const Center(child: Text('Sign in to chat'))
              : StreamBuilder<List<Map<String, dynamic>>>(
                  stream: messagesStream,
                  builder: (context, snapshot) {
                    // Merge REST snapshot + Realtime stream so messages load immediately
                    // even when Realtime disconnects or wakes from background.
                    final byId = <String, Map<String, dynamic>>{};
                    for (final m in _cachedMessages) {
                      final id = m['id']?.toString();
                      if (id != null) byId[id] = m;
                    }
                    if (snapshot.hasData) {
                      for (final m in snapshot.data!) {
                        final id = m['id']?.toString();
                        if (id != null) byId[id] = m;
                      }
                    }
                    final messages = byId.values
                        .where((m) =>
                            (m['sender'] == me && m['recipient'] == widget.friendId) ||
                            (m['sender'] == widget.friendId && m['recipient'] == me))
                        .toList()
                      ..sort((a, b) => (b['created_at'] as String? ?? '')
                          .compareTo(a['created_at'] as String? ?? ''));

                    if (messages.isEmpty && _initialLoading && !snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (messages.isEmpty && _loadError != null && snapshot.hasError) {
                      return Center(
                        child: TextButton(
                          onPressed: () => setState(connect),
                          child: const Text('Chat unavailable · Retry'),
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
                    return ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                      itemCount: messages.length,
                      itemBuilder: (context, i) {
                        final m = messages[i], mine = m['sender'] == me;
                        final time = _formatTime(m['created_at'] as String?);
                        return Align(
                          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 520),
                            child: Container(
                              margin: const EdgeInsets.symmetric(vertical: 4),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: mine
                                    ? const Color(0xFF1C75BC)
                                    : colors.surfaceContainerHighest,
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(18),
                                  topRight: const Radius.circular(18),
                                  bottomLeft: Radius.circular(mine ? 18 : 4),
                                  bottomRight: Radius.circular(mine ? 4 : 18),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    m['body'] as String,
                                    style: TextStyle(
                                      fontSize: 15,
                                      color: mine ? Colors.white : colors.onSurface,
                                    ),
                                  ),
                                  if (time.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      time,
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: mine
                                            ? Colors.white.withOpacity(.72)
                                            : colors.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: input,
                    maxLength: 2000,
                    maxLines: 3,
                    minLines: 1,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => send(),
                    decoration: InputDecoration(
                      hintText: 'Message ${widget.name}',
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
                  color: const Color(0xFF1C75BC),
                  shape: const CircleBorder(),
                  child: IconButton(
                    tooltip: 'Send',
                    onPressed: sending ? null : send,
                    icon: const Icon(Icons.send_rounded, color: Colors.white),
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
