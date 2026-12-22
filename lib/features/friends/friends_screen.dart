import 'dart:async';
import 'friends_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Friends are opt-in. Search is exact-code only; no public account directory.
class FriendsScreen extends StatefulWidget {
  const FriendsScreen({super.key});
  @override
  State<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends State<FriendsScreen> {
  final client = Supabase.instance.client;
  final search = TextEditingController();
  Map<String, dynamic>? self;
  Map<String, dynamic>? found;
  List<Map<String, dynamic>> links = [];
  Map<String, Map<String, dynamic>> profiles = {};
  bool busy = true;
  bool showOnline = true;
  final Set<String> hiddenPresence = {};
  String? error;
  Timer? heartbeat;
  bool loading = false;
  String? activeFriend;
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

  Future<void> _load() async {
    if (client.auth.currentUser == null) {
      if (mounted) setState(() { busy = false; error = 'Sign in to use Friends.'; });
      return;
    }
    if (loading) return;
    loading = true;
    try {
      final me = Map<String, dynamic>.from(await client.rpc('friend_self') as Map);
      showOnline = me['show_online'] == true;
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
      if (mounted) setState(() { self = me; links = relations; profiles = people; if (!otherIds.contains(activeFriend)) activeFriend = null; busy = false; error = null; });
    } catch (e) {
      if (mounted) setState(() { busy = false; error = 'Friends could not load. Check your connection and retry.'; });
    } finally { loading = false; }
  }

  Future<void> _find() async {
    final code = search.text.trim().toUpperCase();
    if (!RegExp(r'^PC-[A-Z2-9]{8}$').hasMatch(code)) {
      setState(() { error = 'Enter a Friend ID like PC-ABCD2345.'; found = null; });
      return;
    }
    try {
      final result = await client.rpc('friend_find', params: {'code': code});
      if (!mounted) return;
      final matches = result as List;
      setState(() {
        found = matches.isEmpty ? null : Map<String, dynamic>.from(matches.first as Map);
        error = matches.isEmpty ? 'No account found with that Friend ID.' : null;
      });
    } catch (_) { if (mounted) setState(() => error = 'Search failed. Try again.'); }
  }

  Future<void> _request() async {
    if (found == null) return;
    try {
      await client.rpc('friend_request',params:{'code':found!['friend_code']});
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Friend request sent.')));
        setState(() => found = null);
        await _load();
      }
    } catch (_) { if (mounted) setState(() => error = 'Could not send request. It may already exist.'); }
  }

  Future<void> _respond(String other,bool accept) async {
    try {
      await client.rpc('friend_respond',params:{'other':other,'accept':accept});
      await _load();
    } catch (_) { if (mounted) setState(() => error = 'Could not update the request.'); }
  }

  Future<void> _removeFriend(String other) async {
    final confirmed = await showDialog<bool>(context: context,builder:(dialog)=>AlertDialog(
      title:const Text('Remove friend?'),
      content:const Text('You will no longer be able to message each other.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(dialog,false),child:const Text('Cancel')),
        FilledButton(onPressed:()=>Navigator.pop(dialog,true),child:const Text('Remove'))],
    ));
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

  @override
  void dispose() { heartbeat?.cancel(); search.dispose(); focusInput.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final myId = self?['user_id'] as String?;
    return Scaffold(
      appBar: AppBar(title: const Text('Friends & chat'), actions: [
        IconButton(onPressed: () { setState(() => busy = true); _load(); }, icon: const Icon(Icons.refresh),tooltip:'Refresh'),
      ]),
      body: busy ? const Center(child:CircularProgressIndicator()) :
        FriendsWorkspace(onClose:()=>setState(()=>activeFriend=null),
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
        directory:ListView(padding:const EdgeInsets.all(16),children:[
          if (error != null) Padding(padding:const EdgeInsets.only(bottom:12),child:Text(error!,style:TextStyle(color:Theme.of(context).colorScheme.error))),
          if (self != null) Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            const Text('Your Friend ID',style:TextStyle(fontWeight:FontWeight.bold)),
            const SizedBox(height:8),
            Row(children:[
              Expanded(child:SelectableText(self!['friend_code'] as String,style:Theme.of(context).textTheme.headlineSmall)),
              IconButton(tooltip:'Copy Friend ID',onPressed:()=>Clipboard.setData(ClipboardData(text:self!['friend_code'] as String)),icon:const Icon(Icons.copy)),
            ]),
            const Text('Share this ID with someone you trust. Requests need your approval.'),
            SwitchListTile(contentPadding: EdgeInsets.zero,title: const Text('Share my activity with friends'),
              subtitle: const Text('On by default. Never public; choose individual friends to hide from below.'),
              value: showOnline,onChanged: (value) {
                setState(() => showOnline = value);
                _pulse();
              }),
          ]))),
          const SizedBox(height:18),
          Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(
            crossAxisAlignment:CrossAxisAlignment.start, children:[
              Text('Your focus profile',style:Theme.of(context).textTheme.titleMedium),
              const SizedBox(height:8),
              TextField(controller:focusInput,maxLength:100,
                decoration:const InputDecoration(labelText:'What are you focusing on?',
                  hintText:'e.g. Reading, deep work, fitness')),
              SwitchListTile(contentPadding:EdgeInsets.zero,
                title:const Text('Share current focus with friends'),
                value:showFocus,onChanged:(v)=>setState(()=>showFocus=v)),
              SwitchListTile(contentPadding:EdgeInsets.zero,
                title:const Text('Show achievements to friends'),
                subtitle:const Text('Off by default. Achievement badges are not available yet.'),
                value:showAchievements,onChanged:(v)=>setState(()=>showAchievements=v)),
              Align(alignment:Alignment.centerRight,
                child:FilledButton(onPressed:_saveFocus,child:const Text('Save profile'))),
            ]))),
          const SizedBox(height:18),
          Text('Find a friend',style:Theme.of(context).textTheme.titleLarge),
          const SizedBox(height:8),
          Row(children:[
            Expanded(child:TextField(controller:search,textCapitalization:TextCapitalization.characters,
              decoration:const InputDecoration(border:OutlineInputBorder(),labelText:'Friend ID',hintText:'PC-ABCD2345'),onSubmitted:(_)=>_find())),
            const SizedBox(width:8),
            FilledButton(onPressed:_find,child:const Text('Search')),
          ]),
          if (found != null) ListTile(
            title:Text(found!['display_name'] as String),
            subtitle:Text(found!['friend_code'] as String),
            trailing:FilledButton(onPressed:_request,child:const Text('Add friend')),
          ),
          const SizedBox(height:22),
          if (links.any((r)=>r['status']=='pending')) Text('Friend requests',style:Theme.of(context).textTheme.titleLarge),
          ...links.where((r)=>r['status']=='pending').map((r){
            final incoming = r['requester'] != myId;
            final other = r['user_a']==myId ? r['user_b'] as String : r['user_a'] as String;
            return ListTile(
              leading:const Icon(Icons.person_add_outlined),
              title:Text(incoming ? 'Incoming request' : 'Request sent'),
              subtitle:Text(incoming ? 'A PageClock reader wants to connect.' : 'Waiting for approval'),
              trailing:incoming ? Wrap(spacing:2,children:[
                IconButton(tooltip:'Decline',onPressed:()=>_respond(other,false),icon:const Icon(Icons.close)),
                IconButton(tooltip:'Accept',onPressed:()=>_respond(other,true),icon:const Icon(Icons.check)),
              ]) : null,
            );
          }),
          const SizedBox(height:16),
          Text('Your friends',style:Theme.of(context).textTheme.titleLarge),
          if (!links.any((r)=>r['status']=='accepted')) const Padding(padding:EdgeInsets.all(12),child:Text('No friends yet. Search by Friend ID to connect.')),
          ...links.where((r)=>r['status']=='accepted').map((r){
            final other = r['user_a']==myId ? r['user_b'] as String : r['user_a'] as String;
            final p = profiles[other];
            final online = _isOnline(p);
            final avatarUrl = p?['avatar_url'] as String?;
            final hasAvatar = avatarUrl != null && avatarUrl.startsWith('https://');
            return ListTile(
              leading: InkWell(
                borderRadius: BorderRadius.circular(22),
                onTap: () => openFriendProfile(context, other),
                child: Tooltip(
                  message: 'View profile',
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      CircleAvatar(
                        radius: 21,
                        backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                        child: hasAvatar
                            ? ClipOval(
                                child: Image.network(
                                  avatarUrl,
                                  width: 42,
                                  height: 42,
                                  fit: BoxFit.cover,
                                  webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                                  errorBuilder: (_, __, ___) => Text(
                                    _avatarInitials(p?['display_name'] as String? ?? 'F'),
                                    style: TextStyle(
                                      fontWeight: FontWeight.w900,
                                      color: Theme.of(context).colorScheme.onPrimaryContainer,
                                    ),
                                  ),
                                ),
                              )
                            : Text(
                                _avatarInitials(p?['display_name'] as String? ?? 'F'),
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                                ),
                              ),
                      ),
                      if (online)
                        Positioned(
                          right: -1,
                          bottom: -1,
                          child: Container(
                            width: 13,
                            height: 13,
                            decoration: BoxDecoration(
                              color: const Color(0xFF58CC02),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Theme.of(context).scaffoldBackgroundColor,
                                width: 2,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              title: Text(
                p?['display_name'] as String? ?? 'PageClock friend',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Row(
                children: [
                  if (online) ...[
                    Container(
                      width: 7,
                      height: 7,
                      decoration: const BoxDecoration(
                        color: Color(0xFF58CC02),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    online ? 'Online' : 'Offline or hidden',
                    style: TextStyle(
                      color: online ? const Color(0xFF58CC02) : null,
                      fontWeight: online ? FontWeight.w700 : null,
                    ),
                  ),
                ],
              ),
              trailing:Row(mainAxisSize:MainAxisSize.min,children:[
                IconButton(tooltip:hiddenPresence.contains(other)?'Allow this friend to see activity':'Hide activity from this friend',
                  icon:Icon(hiddenPresence.contains(other)?Icons.visibility_off_outlined:Icons.visibility_outlined),
                  onPressed:()=>_setPresenceForFriend(other,hiddenPresence.contains(other))),
                IconButton(tooltip:'Remove friend',icon:const Icon(Icons.person_remove_outlined),onPressed:()=>_removeFriend(other)),
              ]),
              selected:activeFriend==other,
              selectedTileColor:Theme.of(context).colorScheme.secondaryContainer,
              shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(12)),
              onTap:()=>setState(()=>activeFriend=other),
            );
          }),
        ])),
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
  String? pendingBody, pendingId;
  Stream<List<Map<String,dynamic>>>? messagesStream;
  @override void initState() { super.initState(); connect(); }
  void connect() {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null) return;
    messagesStream = Supabase.instance.client.from('friend_chat_messages')
        .stream(primaryKey:['id']).eq('thread_id', friendThreadId(me,widget.friendId))
        .order('created_at',ascending:false).limit(200);
  }
  @override void dispose(){input.dispose();super.dispose();}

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
                    if (snapshot.hasError) {
                      return Center(
                        child: TextButton(
                          onPressed: () => setState(connect),
                          child: const Text('Chat unavailable · Retry'),
                        ),
                      );
                    }
                    if (!snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    final messages = snapshot.data!
                        .where((m) =>
                            (m['sender'] == me && m['recipient'] == widget.friendId) ||
                            (m['sender'] == widget.friendId && m['recipient'] == me))
                        .toList();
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
