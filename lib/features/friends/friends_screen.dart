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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Friend profile')),
      body: FutureBuilder<Map<String, dynamic>?>(
        future: profile,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || snapshot.data == null) {
            return Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('Unable to load this friend profile.'),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () => setState(_reload),
                icon: const Icon(Icons.refresh), label: const Text('Retry')),
            ]));
          }
          final row = snapshot.data!;
          final name = row['display_name'] as String? ?? 'PageClock friend';
          final code = row['friend_code'] as String? ?? '';
          final activity = _activity(row);
          return ListView(padding: const EdgeInsets.all(20), children: [
            const SizedBox(height: 12),
            Center(child: CircleAvatar(
              radius: 52,
              backgroundColor: colors.primaryContainer,
              child: (row['avatar_url'] as String? ?? '').startsWith('https://')
                  ? ClipOval(
                      child: Image.network(
                        row['avatar_url'] as String,
                        width: 104,
                        height: 104,
                        fit: BoxFit.cover,
                        webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                        errorBuilder: (_, __, ___) => Icon(
                          Icons.person_outline,
                          size: 58,
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                    )
                  : Icon(Icons.person_outline, size: 58,
                      color: colors.onPrimaryContainer),
            )),
            const SizedBox(height: 12),
            Text('Profile photo',textAlign:TextAlign.center,style:theme.textTheme.labelMedium),
            const SizedBox(height: 16),
            Text(name, textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall),
            const SizedBox(height: 8),
            Center(child: Chip(
              avatar: Icon(activity == 'Online' ? Icons.circle : Icons.schedule,
                size: 14, color: activity == 'Online' ? colors.primary : colors.onSurfaceVariant),
              label: Text(activity),
            )),
            const SizedBox(height: 24),
            if ((row['focus_label'] as String? ?? '').isNotEmpty)
              Card(child:ListTile(
                leading:const Icon(Icons.track_changes_outlined),
                title:const Text('Currently focusing on'),
                subtitle:Text(row['focus_label'] as String),
              )),
            if (row['show_achievements'] == true)
              Card(child:const ListTile(
                leading:Icon(Icons.emoji_events_outlined),
                title:Text('Achievements'),
                subtitle:Text('No verified achievements to display yet.'),
              )),
            Card(child: Column(children: [
              ListTile(
                leading: const Icon(Icons.badge_outlined),
                title: const Text('Friend ID'),
                subtitle: SelectableText(code),
                trailing: IconButton(
                  tooltip: 'Copy Friend ID',
                  icon: const Icon(Icons.copy_outlined),
                  onPressed: code.isEmpty ? null : () {
                    Clipboard.setData(ClipboardData(text: code));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Friend ID copied')));
                  },
                ),
              ),
              const Divider(height: 1),
              const ListTile(
                leading: Icon(Icons.lock_outline),
                title: Text('Privacy'),
                subtitle: Text('Activity is shown only when your friend allows it.'),
              ),
            ])),
            const SizedBox(height: 12),
            Text('Profile details are shared according to your friend’s privacy settings.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant)),
          ]);
        },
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
