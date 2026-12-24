import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/completion_sound_service.dart';
import 'audio_call_screen.dart';
import 'call_service.dart';

/// Listens for incoming audio calls via Supabase Realtime and displays an
/// Instagram-style Accept / Decline overlay while the app is open.
class IncomingCallListener extends StatefulWidget {
  const IncomingCallListener({super.key, required this.child});
  final Widget child;

  @override
  State<IncomingCallListener> createState() => _IncomingCallListenerState();
}

class _IncomingCallListenerState extends State<IncomingCallListener> {
  RealtimeChannel? _channel;
  String? _userId;
  CallSession? _incoming;
  String _callerName = 'Friend';
  String? _callerAvatar;
  final Set<String> _handledIds = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  void _sync() {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == _userId) return;
    _channel?.unsubscribe();
    _channel = null;
    _userId = uid;
    if (uid == null) return;

    _channel = Supabase.instance.client
        .channel('incoming-calls-$uid')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'calls',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'callee_id',
            value: uid,
          ),
          callback: (payload) => _onIncoming(payload.newRecord),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'calls',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'callee_id',
            value: uid,
          ),
          callback: (payload) => _onUpdated(payload.newRecord),
        )
        .subscribe();
  }

  Future<void> _onIncoming(Map<String, dynamic> record) async {
    final call = CallSession.fromJson(record);
    if (!call.isRinging || !_handledIds.add(call.id)) return;
    if (_incoming != null) return;

    String name = 'Friend';
    String? avatar;
    try {
      final profile = await Supabase.instance.client
          .from('friend_profiles')
          .select('display_name, avatar_url')
          .eq('user_id', call.callerId)
          .maybeSingle();
      final fetchedName = (profile?['display_name'] as String?)?.trim();
      if (fetchedName != null && fetchedName.isNotEmpty) name = fetchedName;
      avatar = profile?['avatar_url'] as String?;
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      _incoming = call;
      _callerName = name;
      _callerAvatar = avatar;
    });
    CompletionSoundService.playCalmChime();
  }

  void _onUpdated(Map<String, dynamic> record) {
    final current = _incoming;
    if (current == null) return;
    if (record['id'] != current.id) return;
    final status = record['status'] as String?;
    if (status != null && status != 'ringing' && mounted) {
      setState(() => _incoming = null);
    }
  }

  Future<void> _accept() async {
    final call = _incoming;
    final name = _callerName;
    final avatar = _callerAvatar;
    if (call == null) return;
    setState(() => _incoming = null);
    await openAudioCallScreen(
      context,
      peerId: call.callerId,
      peerName: name,
      peerAvatarUrl: avatar,
      incomingCallId: call.id,
    );
  }

  Future<void> _decline() async {
    final call = _incoming;
    if (call == null) return;
    setState(() => _incoming = null);
    await CallService.endCall(call.id, reason: 'declined');
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  void dispose() {
    _channel?.unsubscribe();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final incoming = _incoming;
    final hasAvatar =
        _callerAvatar != null && _callerAvatar!.startsWith('https://');
    return Stack(
      children: [
        widget.child,
        if (incoming != null)
          Positioned(
            top: 16,
            left: 16,
            right: 16,
            child: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Material(
                    color: const Color(0xFF18202D),
                    elevation: 14,
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: const Color(0xFFFF7A18).withValues(alpha: 0.45),
                        ),
                      ),
                      child: Row(
                        children: [
                          ClipOval(
                            child: Container(
                              width: 48,
                              height: 48,
                              color: const Color(0xFF253042),
                              alignment: Alignment.center,
                              child: hasAvatar
                                  ? Image.network(
                                      _callerAvatar!,
                                      width: 48,
                                      height: 48,
                                      fit: BoxFit.cover,
                                      webHtmlElementStrategy:
                                          WebHtmlElementStrategy.prefer,
                                      errorBuilder: (_, __, ___) => Text(
                                        _initials(_callerName),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    )
                                  : Text(
                                      _initials(_callerName),
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _callerName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                const Text(
                                  'Incoming audio call…',
                                  style: TextStyle(
                                    color: Color(0xFFFF7A18),
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton.filled(
                            tooltip: 'Decline',
                            style: IconButton.styleFrom(
                              backgroundColor: const Color(0xFFEF4444),
                              foregroundColor: Colors.white,
                            ),
                            onPressed: _decline,
                            icon: const Icon(Icons.call_end_rounded, size: 20),
                          ),
                          const SizedBox(width: 8),
                          IconButton.filled(
                            tooltip: 'Accept',
                            style: IconButton.styleFrom(
                              backgroundColor: const Color(0xFF22C55E),
                              foregroundColor: Colors.white,
                            ),
                            onPressed: _accept,
                            icon: const Icon(Icons.call_rounded, size: 20),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
