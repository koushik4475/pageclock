import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/services/notification_service.dart';
import 'admin_service.dart';
import 'campaign_message.dart';
import 'marketing_studio.dart';

import '../auth/application/auth_controller.dart';

final clientAdminStatusProvider = FutureProvider.autoDispose.family<Map<String, dynamic>, String>((ref, id) async {
  ref.watch(authControllerProvider.select((state) => state.user?.id));
  final result = await Supabase.instance.client.rpc('manage_client',
      params: {'operation': 'status', 'target': id});
  return Map<String, dynamic>.from(result as Map);
});

Future<void> composeNotification(BuildContext context, {String? target, String? name,
    List<AdminClient> clients = const []}) async {
  await Navigator.push<void>(context, MaterialPageRoute(builder: (_) => Scaffold(
    appBar: AppBar(title: Text(target == null ? 'Notify all clients' : 'Notify ${name ?? 'client'}')),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      MarketingStudio(fixedRecipient: target, selectAll: target == null,
        clients: target == null ? clients : [AdminClient.fromJson({'id':target,'name':name})]),
    ]),
  )));
}

class ClientActions extends ConsumerStatefulWidget {
  const ClientActions({super.key, required this.id, required this.name});
  final String id, name;
  @override
  ConsumerState<ClientActions> createState() => _ClientActionsState();
}

class _ClientActionsState extends ConsumerState<ClientActions> {
  bool busy = false;
  Future<void> change(String action, String label) async {
    if (busy) return;
    final confirmed = await showDialog<bool>(context: context, builder: (dialog) => AlertDialog(
      title: Text('$label for ${widget.name}?'),
      content: Text(switch (action) {
        'block' => 'Cloud sync and inbox access will stop. Any delegated admin access will be revoked.',
        'unblock' => 'Cloud access will resume. Admin access can be granted separately.',
        'grant' => 'This client will be able to view analytics, manage ordinary clients, and send notifications.',
        _ => 'This client will lose admin permissions.',
      }),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(label)),
      ],
    ));
    if (!mounted || confirmed != true || busy) return;
    setState(() => busy = true);
    try {
      await Supabase.instance.client.rpc('manage_client', params: {'operation': action, 'target': widget.id});
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not change access. Check permissions and retry.')));
    } finally {
      if (mounted) {
        ref.invalidate(clientAdminStatusProvider(widget.id));
        setState(() => busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ref.watch(clientAdminStatusProvider(widget.id)).when(
    loading: () => const LinearProgressIndicator(),
    error: (_, __) => TextButton(onPressed: () => ref.invalidate(clientAdminStatusProvider(widget.id)), child: const Text('Account controls unavailable · Retry')),
    data: (state) {
      final role = state['role'];
      final blocked = state['blocked'] == true;
      final owner = state['actorRole'] == 'owner';
      final editable = role == 'client' || (owner && role == 'sub_admin');
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(blocked ? 'Blocked' : role == 'sub_admin' ? 'Sub-admin' : role == 'owner' ? 'Owner' : 'Client',
            style: Theme.of(context).textTheme.titleMedium),
        Wrap(spacing: 8, runSpacing: 4, children: [
          if (editable && owner && !blocked) OutlinedButton(onPressed: busy ? null : () =>
            change(role == 'client' ? 'grant' : 'revoke', role == 'client' ? 'Grant admin access' : 'Revoke admin access'),
            child: Text(role == 'client' ? 'Grant admin access' : 'Revoke admin access')),
          if (editable) OutlinedButton(onPressed: busy ? null : () =>
            change(blocked ? 'unblock' : 'block', blocked ? 'Unblock' : 'Block'),
            child: Text(blocked ? 'Unblock' : 'Block')),
          if (!blocked) TextButton(onPressed: busy ? null : () =>
            composeNotification(context, target: widget.id, name: widget.name), child: const Text('Send notification')),
        ]),
      ]);
    },
  );
}

final clientInboxProvider = FutureProvider.autoDispose((ref) async {
  final uid = ref.watch(authControllerProvider.select((state) => state.user?.id));
  if (uid == null) return <Map<String, dynamic>>[];
  final timer = Timer(const Duration(seconds: 30), ref.invalidateSelf);
  ref.onDispose(timer.cancel);
  return Supabase.instance.client.from('client_messages').select('id,body,created_at,campaign_id')
      .order('created_at', ascending: false).limit(100);
});

class ClientInbox extends ConsumerWidget {
  const ClientInbox({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    appBar: AppBar(title: const Text('Notifications'), actions: [
      IconButton(tooltip: 'Refresh', onPressed: () => ref.invalidate(clientInboxProvider), icon: const Icon(Icons.refresh)),
    ]),
    body: ref.watch(clientInboxProvider).when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(child: TextButton(onPressed: () => ref.invalidate(clientInboxProvider), child: const Text('Could not load notifications · Retry'))),
      data: (messages) => messages.isEmpty ? const Center(child: Text('No notifications yet. New messages from PageClock administrators will appear here.')) :
        ListView.separated(itemCount: messages.length, separatorBuilder: (_, __) => const Divider(),
          itemBuilder: (_, i) {
            final date = DateTime.parse(messages[i]['created_at'] as String).toLocal();
            final campaignId = messages[i]['campaign_id'] as String?;
            return ListTile(title: Text(messages[i]['body'] as String),
              trailing: campaignId == null ? null : const Icon(Icons.chevron_right),
              onTap: campaignId == null ? null : () async {
                try {
                  final row = await Supabase.instance.client.from('campaign_content')
                      .select('title,html,image_data').eq('id',campaignId).single();
                  if (!context.mounted) return;
                  await showDialog<void>(context:context,builder:(dialog)=>AlertDialog(
                    content:SingleChildScrollView(child:CampaignMessage(title:row['title'] as String,
                      source:row['html'] as String,image:row['image_data'] as String?)),
                    actions:[TextButton(onPressed:()=>Navigator.pop(dialog),child:const Text('Close'))]));
                } catch (_) {
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content:Text('Could not load message. Tap to retry.')));
                }
              },
              subtitle: Text(MaterialLocalizations.of(context).formatMediumDate(date)));
          }),
    ),
  );
}

class HomeNotification extends ConsumerStatefulWidget {
  const HomeNotification({super.key});

  @override
  ConsumerState<HomeNotification> createState() => _HomeNotificationState();
}

class _HomeNotificationState extends ConsumerState<HomeNotification> {
  bool _checking = false;
  String? _account;

  Future<void> _alertOnNewMessage(List<Map<String, dynamic>> messages) async {
    final account = Supabase.instance.client.auth.currentUser?.id;
    if (!mounted || account == null || messages.isEmpty || _checking) return;
    _checking = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'client_message_last_seen_$account';
      final latest = messages.first;
      final id = latest['id'] as String;
      if (_account != account) _account = account;
      if (prefs.getString(key) == id) return;
      // Persist before displaying so rebuilds and restarts never replay alerts.
      await prefs.setString(key, id);
      if (!mounted || Supabase.instance.client.auth.currentUser?.id != account) return;
      final body = latest['body'] as String;
      await NotificationService.showClientMessage(body: body, id: id);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('New message from PageClock'),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Dismiss')),
            FilledButton(onPressed: () {
              Navigator.pop(dialog);
              Navigator.push(context, MaterialPageRoute(builder: (_) => const ClientInbox()));
            }, child: const Text('Read messages')),
          ],
        ),
      );
    } catch (error) {
      debugPrint('[ClientMessages] Could not display alert: $error');
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(clientInboxProvider, (previous, next) {
      final messages = next.asData?.value;
      if (messages != null && messages.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _alertOnNewMessage(messages);
        });
      }
    });
    final inbox = ref.watch(clientInboxProvider);
    final messages = inbox.asData?.value;
    return Card(
      child: ListTile(
        leading: const Icon(Icons.notifications_outlined),
        title: const Text('Notifications'),
        subtitle: Text(
          inbox.hasError
              ? 'Unable to load messages. Tap to retry.'
              : inbox.isLoading
                  ? 'Checking for messages…'
                  : messages == null || messages.isEmpty
                      ? 'No messages yet'
                      : messages.first['body'] as String,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const ClientInbox()),
        ),
      ),
    );
  }
}
