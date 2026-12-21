import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'friend_profile_activity.dart';
import 'friends_workspace.dart';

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
  bool showActivity = false;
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
          final mine = await client.from('friend_focus_settings').select('show_focus,show_activity').eq('user_id', me['user_id']).maybeSingle();
          showFocus = mine?['show_focus'] == true;
          showActivity = mine?['show_activity'] == true;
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
        'visible_activity': showActivity,
      });
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Profile visibility saved')));
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save profile privacy settings')));
    }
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
        conversation:activeFriend == null ? null : FriendChatScreen(key:ValueKey(activeFriend),
          friendId:activeFriend!,name:profiles[activeFriend]?['display_name'] as String? ?? 'Friend',
          onClose:()=>setState(()=>activeFriend=null)),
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
                title:const Text('Share weekly focus statistics'),
                subtitle:const Text('Share total focus time, sessions and active days from the last 7 days. Reading titles and notes stay private.'),
                value:showActivity,onChanged:(v)=>setState(()=>showActivity=v)),
              SwitchListTile(contentPadding:EdgeInsets.zero,
                title:const Text('Show achievements to friends'),
                subtitle:const Text('Off by default. Verified badges will appear here when available.'),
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
            final last = DateTime.tryParse(p?['last_seen_at'] as String? ?? '');
            final online = p?['show_online']==true && last!=null && DateTime.now().difference(last.toUtc()) < const Duration(seconds:100);
            final avatarUrl = p?['avatar_url'] as String?;
            final hasAvatar = avatarUrl != null && avatarUrl.startsWith('https://');
            return ListTile(
              leading: InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => openFriendProfile(context, other),
                child: Tooltip(
                  message: 'View profile',
                  child: CircleAvatar(
                    radius: 20,
                    backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                    child: hasAvatar
                        ? ClipOval(
                            child: Image.network(
                              avatarUrl,
                              width: 40,
                              height: 40,
                              fit: BoxFit.cover,
                              webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                              errorBuilder: (_, __, ___) => Icon(
                                Icons.account_circle_outlined,
                                color: Theme.of(context).colorScheme.onPrimaryContainer,
                              ),
                            ),
                          )
                        : Icon(
                            Icons.account_circle_outlined,
                            color: Theme.of(context).colorScheme.onPrimaryContainer,
                          ),
                  ),
                ),
              ),
              title:Text(p?['display_name'] as String? ?? 'PageClock friend'),
              subtitle:Text(online ? 'Online' : 'Offline or hidden'),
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

/// Opens the friend's full PageClock profile.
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
    final client = Supabase.instance.client;
    final fetched = await client.from('friend_profiles')
        .select('display_name,friend_code,avatar_url,created_at')
        .eq('user_id', widget.friendId).maybeSingle();
    if (fetched == null) return null;

    final row = Map<String, dynamic>.from(fetched);
    try {
      final presence = await client.rpc('friend_presence_view',
        params: {'other': widget.friendId});
      if (presence is List && presence.isNotEmpty) {
        row.addAll(Map<String, dynamic>.from(presence.first as Map));
      }
    } catch (_) {
      // Presence stays private when the filtered RPC is unavailable.
    }

    try {
      final focus = await client.rpc('friend_focus_view',
        params: {'other': widget.friendId});
      if (focus is List && focus.isNotEmpty) {
        row.addAll(Map<String, dynamic>.from(focus.first as Map));
      }
    } catch (_) {
      // The identity profile still works if optional preferences are not deployed.
    }

    try {
      final activity = await client.rpc('friend_profile_activity_view',
        params: {'other': widget.friendId});
      if (activity is List && activity.isNotEmpty) {
        row['weekly_activity'] = FriendWeeklyActivity.fromJson(
          Map<String, dynamic>.from(activity.first as Map));
      }
    } catch (_) {
      // Fail closed. Never query another user's reading_sessions from the client.
    }
    return row;
  }

  String _activityLabel(Map<String, dynamic> row) {
    if (row['show_online'] != true) return 'Activity hidden';
    final seen = DateTime.tryParse(row['last_seen_at'] as String? ?? '');
    if (seen == null) return 'Status unavailable';
    final age = DateTime.now().toUtc().difference(seen.toUtc());
    if (!age.isNegative && age < const Duration(seconds: 100)) return 'Online';
    if (age.isNegative) return 'Recently active';
    return 'Last seen ${MaterialLocalizations.of(context).formatMediumDate(seen.toLocal())}';
  }

  String _joinedLabel(Map<String, dynamic> row) {
    final createdAt = DateTime.tryParse(row['created_at'] as String? ?? '');
    if (createdAt == null) return 'PageClock friend';
    return 'Profile created ${MaterialLocalizations.of(context).formatMediumDate(createdAt.toLocal())}';
  }

  String _initial(String name) {
    final trimmed = name.trim();
    return trimmed.isEmpty ? '?' : String.fromCharCode(trimmed.runes.first).toUpperCase();
  }

  Future<void> _copyFriendCode(String code) async {
    if (code.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Friend ID copied')));
  }

  void _openChat(String name) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => FriendChatScreen(friendId: widget.friendId, name: name)));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Friend profile'),
        actions: [
          IconButton(
            tooltip: 'Refresh profile',
            onPressed: () => setState(_reload),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: FutureBuilder<Map<String, dynamic>?>(
        future: profile,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || snapshot.data == null) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.person_off_outlined, size: 42,
                      color: colors.onSurfaceVariant),
                    const SizedBox(height: 12),
                    const Text('This friend profile is unavailable.'),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => setState(_reload),
                      icon: const Icon(Icons.refresh),
                      label: const Text('Retry')),
                  ],
                ),
              ),
            );
          }

          final row = snapshot.data!;
          final name = row['display_name'] as String? ?? 'PageClock friend';
          final code = row['friend_code'] as String? ?? '';
          final activityLabel = _activityLabel(row);
          final weeklyActivity = row['weekly_activity'] as FriendWeeklyActivity?;

          return LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 580;
              final crossAxisCount = wide ? 3 : 2;
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 780),
                  child: RefreshIndicator(
                    onRefresh: () async {
                      final next = _loadProfile();
                      setState(() => profile = next);
                      await next;
                    },
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: EdgeInsets.fromLTRB(
                        wide ? 24 : 16, 16, wide ? 24 : 16, 28),
                      children: [
                        _profileHero(
                          context,
                          row: row,
                          name: name,
                          activityLabel: activityLabel),
                        const SizedBox(height: 22),
                        _sectionTitle(context, 'Statistics',
                          trailing: 'Last 7 days'),
                        const SizedBox(height: 10),
                        _statistics(context, weeklyActivity, crossAxisCount),
                        if ((row['focus_label'] as String? ?? '').trim().isNotEmpty) ...[
                          const SizedBox(height: 22),
                          _sectionTitle(context, 'Currently focusing on'),
                          const SizedBox(height: 10),
                          _focusCard(context, row['focus_label'] as String),
                        ],
                        if (row['show_achievements'] == true) ...[
                          const SizedBox(height: 22),
                          _sectionTitle(context, 'Achievements'),
                          const SizedBox(height: 10),
                          _achievementsCard(context),
                        ],
                        const SizedBox(height: 22),
                        _sectionTitle(context, 'Friendship'),
                        const SizedBox(height: 10),
                        _friendshipCard(context, row, code),
                        const SizedBox(height: 18),
                        _privacyNote(context),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _profileHero(
    BuildContext context, {
    required Map<String, dynamic> row,
    required String name,
    required String activityLabel,
  }) {
    final colors = Theme.of(context).colorScheme;
    final avatarUrl = row['avatar_url'] as String? ?? '';
    final safeAvatar = avatarUrl.startsWith('https://');

    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 126,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [colors.primary, colors.tertiary, colors.secondary],
                ),
              ),
              child: Stack(
                children: [
                  Positioned(
                    right: -10,
                    top: -24,
                    child: Icon(Icons.auto_stories_rounded, size: 154,
                      color: colors.onPrimary.withValues(alpha: 0.10)),
                  ),
                  Positioned(
                    right: 28,
                    bottom: 14,
                    child: Icon(Icons.schedule_rounded, size: 34,
                      color: colors.onPrimary.withValues(alpha: 0.24)),
                  ),
                  Positioned(
                    left: 22,
                    top: 18,
                    child: Text('PAGECLOCK',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colors.onPrimary.withValues(alpha: 0.78),
                        letterSpacing: 2.1,
                        fontWeight: FontWeight.w700)),
                  ),
                ],
              ),
            ),
          ),
          Stack(
            clipBehavior: Clip.none,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(126, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name, maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    Text('PageClock friend',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant)),
                    const SizedBox(height: 8),
                    _statusPill(context, activityLabel),
                  ],
                ),
              ),
              Positioned(
                left: 18,
                top: -42,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: colors.surface,
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.primary, width: 2.4),
                    boxShadow: [
                      BoxShadow(color: colors.shadow.withValues(alpha: 0.16),
                        blurRadius: 12, offset: const Offset(0, 4)),
                    ],
                  ),
                  child: CircleAvatar(
                    radius: 40,
                    backgroundColor: colors.primaryContainer,
                    child: safeAvatar
                      ? ClipOval(
                          child: Image.network(
                            avatarUrl,
                            width: 80,
                            height: 80,
                            fit: BoxFit.cover,
                            webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                            errorBuilder: (_, __, ___) => _avatarFallback(context, name),
                          ),
                        )
                      : _avatarFallback(context, name),
                  ),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _openChat(name),
                icon: const Icon(Icons.chat_bubble_outline_rounded),
                label: const Text('Message'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _avatarFallback(BuildContext context, String name) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Text(_initial(name),
        style: Theme.of(context).textTheme.headlineMedium?.copyWith(
          color: colors.onPrimaryContainer, fontWeight: FontWeight.w800)),
    );
  }

  Widget _statusPill(BuildContext context, String label) {
    final colors = Theme.of(context).colorScheme;
    final online = label == 'Online';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(30)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(online ? Icons.circle : Icons.schedule_rounded, size: 10,
            color: online ? colors.primary : colors.onSurfaceVariant),
          const SizedBox(width: 6),
          Flexible(
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall)),
        ],
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String title, {String? trailing}) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: Text(title,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w800))),
        if (trailing != null)
          Text(trailing,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: colors.onSurfaceVariant)),
      ],
    );
  }

  Widget _statistics(
    BuildContext context,
    FriendWeeklyActivity? activity,
    int crossAxisCount,
  ) {
    final colors = Theme.of(context).colorScheme;
    if (activity == null) {
      return Card(
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: colors.outlineVariant)),
        child: ListTile(
          leading: CircleAvatar(
            backgroundColor: colors.surfaceContainerHighest,
            child: Icon(Icons.lock_outline, color: colors.onSurfaceVariant)),
          title: const Text('Activity not shared'),
          subtitle: const Text(
            'Your friend can choose to share weekly totals. '
            'Private sessions, reading titles and notes stay private.'),
        ),
      );
    }

    final metrics = [
      _MetricData(label: 'Focus time', value: activity.focusTimeLabel,
        icon: Icons.timer_outlined, color: colors.primary),
      _MetricData(label: 'Sessions', value: '${activity.sessionCount}',
        icon: Icons.auto_stories_outlined, color: colors.tertiary),
      _MetricData(label: 'Active days', value: '${activity.activeDays}/7',
        icon: Icons.calendar_today_outlined, color: colors.secondary),
    ];

    return GridView.count(
      crossAxisCount: crossAxisCount,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      crossAxisSpacing: 10,
      mainAxisSpacing: 10,
      childAspectRatio: crossAxisCount == 3 ? 1.45 : 1.35,
      children: metrics.map((metric) => _MetricCard(metric: metric)).toList(),
    );
  }

  Widget _focusCard(BuildContext context, String focusLabel) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant)),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: colors.primaryContainer,
          child: Icon(Icons.track_changes_rounded, color: colors.onPrimaryContainer)),
        title: Text(focusLabel),
        subtitle: const Text('Shared current focus'),
      ),
    );
  }

  Widget _achievementsCard(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant)),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: colors.tertiaryContainer,
          child: Icon(Icons.emoji_events_rounded, color: colors.onTertiaryContainer)),
        title: const Text('Achievement sharing enabled'),
        subtitle: const Text(
          'Verified badges will appear here when PageClock achievements are available.'),
      ),
    );
  }

  Widget _friendshipCard(
    BuildContext context,
    Map<String, dynamic> row,
    String code,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant)),
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.badge_outlined),
            title: const Text('Friend ID'),
            subtitle: SelectableText(code.isEmpty ? 'Unavailable' : code),
            trailing: IconButton(
              tooltip: 'Copy Friend ID',
              icon: const Icon(Icons.copy_outlined),
              onPressed: code.isEmpty ? null : () => _copyFriendCode(code)),
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.calendar_month_outlined),
            title: const Text('Friend profile'),
            subtitle: Text(_joinedLabel(row)),
          ),
        ],
      ),
    );
  }

  Widget _privacyNote(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.58),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield_outlined, color: colors.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Profile details are shared according to your friend’s privacy settings. '
              'Personal reading notes and session details are never shown here.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}

class _MetricData {
  const _MetricData({
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
  });

  final String label;
  final String value;
  final IconData icon;
  final Color color;
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({required this.metric});
  final _MetricData metric;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(metric.icon, color: metric.color, size: 22),
            const SizedBox(height: 8),
            Text(metric.value, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800)),
            const SizedBox(height: 2),
            Text(metric.label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colors.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}

class FriendChatScreen extends StatefulWidget {
  const FriendChatScreen({super.key,required this.friendId,required this.name,this.onClose});
  final VoidCallback? onClose;
  final String friendId,name;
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
    return Scaffold(appBar:AppBar(automaticallyImplyLeading:false, leading:widget.onClose==null?null:IconButton(tooltip:'Close conversation',onPressed:widget.onClose,icon:const Icon(Icons.arrow_back)),title:TextButton(onPressed:()=>openFriendProfile(context,widget.friendId),
      child:Text(widget.name)),actions:[IconButton(tooltip:'View profile',onPressed:()=>openFriendProfile(context,widget.friendId),icon:const Icon(Icons.account_circle_outlined))]),body:Column(children:[
      Expanded(child:me==null?const Center(child:Text('Sign in to chat')):StreamBuilder<List<Map<String,dynamic>>>(
        stream:messagesStream,
        builder:(context,snapshot){
          if(snapshot.hasError)return Center(child:TextButton(onPressed:()=>setState(connect),child:const Text('Chat unavailable · Retry')));
          if(!snapshot.hasData)return const Center(child:CircularProgressIndicator());
          final messages=snapshot.data!.where((m)=>
            (m['sender']==me && m['recipient']==widget.friendId) ||
            (m['sender']==widget.friendId && m['recipient']==me)).toList();
          if(messages.isEmpty)return const Center(child:Text('Say hello to your friend!'));
          return ListView.builder(reverse:true,padding:const EdgeInsets.all(12),itemCount:messages.length,itemBuilder:(context,i){
            final m=messages[i],mine=m['sender']==me;
            return Align(alignment:mine?Alignment.centerRight:Alignment.centerLeft,
              child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:520),
                child:Card(elevation:0,color:mine?Theme.of(context).colorScheme.primaryContainer:
                  Theme.of(context).colorScheme.surfaceContainerHighest,
                  child:Padding(padding:const EdgeInsets.symmetric(horizontal:16,vertical:10),
                    child:SelectableText(m['body'] as String,style:TextStyle(color:mine?
                      Theme.of(context).colorScheme.onPrimaryContainer:Theme.of(context).colorScheme.onSurface))))));
          });
        },
      )),
      SafeArea(child:Padding(padding:const EdgeInsets.all(8),child:Row(children:[
        Expanded(child:TextField(controller:input,maxLength:2000,maxLines:3,minLines:1,
          decoration:const InputDecoration(hintText:'Message your friend',border:OutlineInputBorder()))),
        IconButton(tooltip:'Send',onPressed:sending?null:send,icon:const Icon(Icons.send)),
      ]))),
    ]));
  }
}
