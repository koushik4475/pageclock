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
        ref.invalidate(adminDashboardProvider);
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
  Widget build(BuildContext context, WidgetRef ref) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0xFF11161F) : const Color(0xFFFBF7F2);
    final cardBg = dark ? const Color(0xFF18202D) : Colors.white;
    final border = dark ? const Color(0xFF263042) : const Color(0xFFEDE5DC);
    final muted = dark ? const Color(0xFF9FB2BC) : const Color(0xFF59647A);
    const accent = Color(0xFFFF7A18);

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        title: const Text(
          'Notifications',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: () => ref.invalidate(clientInboxProvider),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: ref.watch(clientInboxProvider).when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, __) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: border),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.cloud_off_rounded, color: accent, size: 28),
                  const SizedBox(height: 10),
                  Text(
                    'Could not load notifications.',
                    style: TextStyle(color: muted, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.tonal(
                    onPressed: () => ref.invalidate(clientInboxProvider),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        ),
        data: (messages) => messages.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 360),
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: cardBg,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: border),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: accent.withOpacity(dark ? 0.16 : 0.12),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: accent.withOpacity(0.28)),
                          ),
                          child: const Icon(
                            Icons.notifications_none_rounded,
                            color: accent,
                            size: 24,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          'No notifications yet',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'New messages from PageClock administrators will appear here.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, color: muted, height: 1.4),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : ListView.separated(
                padding: const EdgeInsets.all(16),
                itemCount: messages.length,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (_, i) {
                  final date = DateTime.parse(messages[i]['created_at'] as String).toLocal();
                  final campaignId = messages[i]['campaign_id'] as String?;
                  final isCampaign = campaignId != null;
                  final body = messages[i]['body'] as String;
                  return Material(
                    color: cardBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: border),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: !isCampaign
                          ? null
                          : () async {
                              try {
                                final row = await Supabase.instance.client
                                    .from('campaign_content')
                                    .select('title,html,image_data')
                                    .eq('id', campaignId)
                                    .single();
                                if (!context.mounted) return;
                                await showDialog<void>(
                                  context: context,
                                  builder: (dialog) => AlertDialog(
                                    content: SingleChildScrollView(
                                      child: CampaignMessage(
                                        title: row['title'] as String,
                                        source: row['html'] as String,
                                        image: row['image_data'] as String?,
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(dialog),
                                        child: const Text('Close'),
                                      ),
                                    ],
                                  ),
                                );
                              } catch (_) {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Could not load message. Tap to retry.'),
                                    ),
                                  );
                                }
                              }
                            },
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: accent.withOpacity(dark ? 0.16 : 0.12),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: accent.withOpacity(0.28)),
                              ),
                              child: Icon(
                                isCampaign
                                    ? Icons.campaign_rounded
                                    : Icons.notifications_rounded,
                                color: accent,
                                size: 20,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    body,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.4,
                                      fontWeight: FontWeight.w600,
                                      color: dark ? Colors.white : const Color(0xFF1A1D24),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        MaterialLocalizations.of(context)
                                            .formatMediumDate(date),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: muted,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      if (isCampaign)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: accent.withOpacity(dark ? 0.18 : 0.12),
                                            borderRadius: BorderRadius.circular(20),
                                          ),
                                          child: const Text(
                                            'Announcement',
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w700,
                                              color: accent,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            if (isCampaign) ...[
                              const SizedBox(width: 8),
                              Padding(
                                padding: const EdgeInsets.only(top: 9),
                                child: Icon(
                                  Icons.chevron_right_rounded,
                                  color: muted,
                                  size: 20,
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
      ),
    );
  }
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
    final hasMessages = messages != null && messages.isNotEmpty;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = dark ? const Color(0xFF18202D) : Colors.white;
    final border = dark ? const Color(0xFF263042) : const Color(0xFFEDE5DC);
    final muted = dark ? const Color(0xFF9FB2BC) : const Color(0xFF59647A);
    const accent = Color(0xFFFF7A18);

    return Material(
      color: cardBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const ClientInbox()),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: accent.withOpacity(dark ? 0.16 : 0.12),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: accent.withOpacity(0.28)),
                ),
                child: Icon(
                  hasMessages
                      ? Icons.notifications_active_rounded
                      : Icons.notifications_outlined,
                  color: accent,
                  size: 20,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          'Notifications',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: dark ? Colors.white : const Color(0xFF1A1D24),
                          ),
                        ),
                        if (hasMessages) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: accent.withOpacity(dark ? 0.2 : 0.14),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              '${messages.length}',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: accent,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      inbox.hasError
                          ? 'Unable to load messages. Tap to retry.'
                          : inbox.isLoading
                              ? 'Checking for messages…'
                              : !hasMessages
                                  ? 'No messages yet'
                                  : messages.first['body'] as String,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: muted,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(Icons.chevron_right_rounded, color: muted, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}
