import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/models/reading_session.dart';
import '../../core/settings/app_settings.dart';
import '../../stats/stats_engine.dart';
import '../auth/application/auth_controller.dart';
import '../auth/presentation/auth_dialogs.dart';
import '../friends/friends_screen.dart';

/// Duolingo-inspired Client Profile screen backed by live PageClock session,
/// streak, and Supabase friend data.
class ClientProfileScreen extends ConsumerStatefulWidget {
  final List<ReadingSession> sessions;
  final AppSettings settings;
  final VoidCallback? onOpenSettings;

  const ClientProfileScreen({
    super.key,
    required this.sessions,
    required this.settings,
    this.onOpenSettings,
  });

  @override
  ConsumerState<ClientProfileScreen> createState() => _ClientProfileScreenState();
}

class _ClientProfileScreenState extends ConsumerState<ClientProfileScreen> {
  bool _showAllAchievements = false;
  bool _loadingSocial = true;
  String? _friendCode;
  List<Map<String, dynamic>> _friends = [];

  @override
  void initState() {
    super.initState();
    _loadSocial();
  }

  Future<void> _loadSocial() async {
    final client = Supabase.instance.client;
    if (client.auth.currentUser == null) {
      if (mounted) setState(() => _loadingSocial = false);
      return;
    }
    try {
      final me = Map<String, dynamic>.from(await client.rpc('friend_self') as Map);
      final code = me['friend_code'] as String?;
      final rows = await client
          .from('friend_links')
          .select('user_a,user_b,status')
          .eq('status', 'accepted');
      final otherIds = (rows as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .map((r) => r['user_a'] == me['user_id']
              ? r['user_b'] as String
              : r['user_a'] as String)
          .toList();

      final people = <Map<String, dynamic>>[];
      if (otherIds.isNotEmpty) {
        final result = await client
            .from('friend_profiles')
            .select('user_id,friend_code,display_name,avatar_url')
            .inFilter('user_id', otherIds);
        for (final item in result as List) {
          final p = Map<String, dynamic>.from(item as Map);
          try {
            final presence = await client
                .rpc('friend_presence_view', params: {'other': p['user_id']});
            if (presence is List && presence.isNotEmpty) {
              p.addAll(Map<String, dynamic>.from(presence.first as Map));
            }
          } catch (_) {}
          people.add(p);
        }
      }
      if (mounted) {
        setState(() {
          _friendCode = code;
          _friends = people;
          _loadingSocial = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingSocial = false);
    }
  }

  String _formatHours(int totalMinutes) {
    if (totalMinutes < 60) return '${totalMinutes}m';
    final h = totalMinutes ~/ 60;
    final m = totalMinutes % 60;
    return m == 0 ? '${h}h' : '${h}h ${m}m';
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  String _joinedLabel() {
    try {
      final createdAtRaw = Supabase.instance.client.auth.currentUser?.createdAt;
      if (createdAtRaw != null) {
        final dt = DateTime.tryParse(createdAtRaw);
        if (dt != null) return 'Joined ${DateFormat('MMMM yyyy').format(dt.toLocal())}';
      }
    } catch (_) {}
    return 'PageClock member';
  }

  void _copyFriendId() {
    final code = _friendCode;
    if (code == null || code.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Friend ID is loading — try again in a moment.')),
      );
      return;
    }
    Clipboard.setData(ClipboardData(text: code));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied Friend ID: $code')),
    );
  }

  void _openFriends() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const FriendsScreen()),
    ).then((_) => _loadSocial());
  }

  @override
  Widget build(BuildContext context) {
    final authUser = ref.watch(authControllerProvider.select((s) => s.user));
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF131F24) : theme.scaffoldBackgroundColor;
    final cardBorder = isDark ? const Color(0xFF37464F) : theme.colorScheme.outline;
    final muted = isDark ? const Color(0xFF9FB2BC) : theme.colorScheme.onSurfaceVariant;
    final textPrimary = isDark ? Colors.white : theme.colorScheme.onSurface;
    const accentBlue = Color(0xFF49C0F8);
    const heroBlue = Color(0xFF1C75BC);

    final displayName = (authUser?.displayName?.trim().isNotEmpty == true)
        ? authUser!.displayName!.trim()
        : (widget.settings.profileName.trim().isNotEmpty
            ? widget.settings.profileName.trim()
            : 'PageClock reader');
    final handle = _friendCode ??
        (authUser?.email.isNotEmpty == true ? authUser!.email : 'local profile');
    final avatarUrl = authUser?.avatarUrl?.trim();
    final hasAvatar = avatarUrl != null && avatarUrl.startsWith('https://');

    final completedSessions = widget.sessions
        .where((s) => s.deletedAt == null && s.endedAtUtc != null)
        .toList();
    final dailyTotals = StatsEngine.calculateDailyTotals(widget.sessions);
    final totalMinutes = dailyTotals.values.fold<int>(0, (sum, m) => sum + m);
    final totalHours = totalMinutes ~/ 60;
    final goalHits = dailyTotals.values
        .where((m) => m >= widget.settings.dailyGoalMinutes.clamp(1, 1440))
        .length;
    final today = DateTime.now();
    final streaks = StatsEngine.calculateStreaks(
      dailyTotals: dailyTotals,
      today: DateTime(today.year, today.month, today.day),
      thresholdMinutes: widget.settings.streakThresholdMinutes,
    );

    final achievements = [
      _AchievementData(
        title: 'Legendary',
        subtitle: 'Reach ${ _nextTarget(streaks.currentStreak, [3, 7, 14, 30, 60, 100, 180]) } day streak',
        current: streaks.currentStreak,
        tiers: const [3, 7, 14, 30, 60, 100, 180],
        color: const Color(0xFF2B70C9),
        icon: Icons.emoji_events_rounded,
        iconColor: const Color(0xFFFFC800),
      ),
      _AchievementData(
        title: 'Challenger',
        subtitle: 'Focus for ${_nextTarget(totalHours, [1, 5, 10, 25, 50, 100, 250])} total hours',
        current: totalHours,
        tiers: const [1, 5, 10, 25, 50, 100, 250],
        color: const Color(0xFFCE82FF),
        icon: Icons.schedule_rounded,
        iconColor: Colors.white,
      ),
      _AchievementData(
        title: 'Wildfire',
        subtitle: 'Complete ${_nextTarget(completedSessions.length, [5, 10, 25, 50, 100, 250, 500])} focus sessions',
        current: completedSessions.length,
        tiers: const [5, 10, 25, 50, 100, 250, 500],
        color: const Color(0xFFFF4B4B),
        icon: Icons.local_fire_department_rounded,
        iconColor: const Color(0xFFFFC800),
      ),
      _AchievementData(
        title: 'Peak Focus',
        subtitle: 'Reach ${_nextTarget(streaks.bestStreak, [3, 7, 14, 30, 60, 100, 180])} best streak',
        current: streaks.bestStreak,
        tiers: const [3, 7, 14, 30, 60, 100, 180],
        color: const Color(0xFF58CC02),
        icon: Icons.workspace_premium_rounded,
        iconColor: Colors.white,
      ),
      _AchievementData(
        title: 'Goal Crusher',
        subtitle: 'Hit daily goal ${_nextTarget(goalHits, [3, 7, 14, 30, 60, 100])} days',
        current: goalHits,
        tiers: const [3, 7, 14, 30, 60, 100],
        color: const Color(0xFF1CB0F6),
        icon: Icons.flag_rounded,
        iconColor: Colors.white,
      ),
    ];

    final visibleAchievements =
        _showAllAchievements ? achievements : achievements.take(3).toList();
    final hiddenCount = achievements.length - 3;

    return Scaffold(
      backgroundColor: bg,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 36),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // ── Top Hero Banner ────────────────────────────────────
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
                            tooltip: 'Account & settings',
                            onPressed: () {
                              if (authUser != null) {
                                showAccountMenuDialog(context);
                              } else {
                                widget.onOpenSettings?.call();
                              }
                            },
                            icon: const Icon(Icons.settings_outlined, color: Colors.white),
                          ),
                        ),
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 18),
                            child: Container(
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
                                        webHtmlElementStrategy:
                                            WebHtmlElementStrategy.prefer,
                                        errorBuilder: (_, __, ___) => Center(
                                          child: Text(
                                            _initials(displayName),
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
                                          _initials(displayName),
                                          style: const TextStyle(
                                            fontSize: 36,
                                            fontWeight: FontWeight.w900,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // ── Identity & Actions ─────────────────────────────────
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
                              displayName,
                              style: TextStyle(
                                fontSize: 26,
                                fontWeight: FontWeight.w900,
                                color: textPrimary,
                                letterSpacing: -0.5,
                              ),
                            ),
                          ),
                          if (_friendCode != null)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: cardBorder.withOpacity(.35),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: cardBorder),
                              ),
                              child: Text(
                                _friendCode!,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: textPrimary,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        handle,
                        style: TextStyle(fontSize: 14, color: muted),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _joinedLabel(),
                        style: TextStyle(fontSize: 14, color: muted),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          InkWell(
                            onTap: _openFriends,
                            borderRadius: BorderRadius.circular(6),
                            child: Text(
                              '${_friends.length} Friends',
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: accentBlue,
                              ),
                            ),
                          ),
                          const SizedBox(width: 16),
                          Text(
                            '${completedSessions.length} Sessions',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: accentBlue,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _openFriends,
                              icon: const Icon(Icons.person_add_alt_1_rounded, color: accentBlue),
                              label: const Text(
                                'ADD FRIENDS',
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
                            onPressed: _copyFriendId,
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

                // ── Statistics 2x2 Grid ────────────────────────────────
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
                            child: _StatCard(
                              icon: Icons.local_fire_department_rounded,
                              iconColor: const Color(0xFFFF9600),
                              value: '${streaks.currentStreak}',
                              label: 'Day streak',
                              borderColor: cardBorder,
                              textColor: textPrimary,
                              mutedColor: muted,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _StatCard(
                              icon: Icons.bolt_rounded,
                              iconColor: const Color(0xFFFFC800),
                              value: _formatHours(totalMinutes),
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
                            child: _StatCard(
                              icon: Icons.diamond_rounded,
                              iconColor: const Color(0xFF49C0F8),
                              value: '${streaks.bestStreak}',
                              label: 'Best streak',
                              badge: streaks.bestStreak > 0 ? 'RECORD' : null,
                              borderColor: cardBorder,
                              textColor: textPrimary,
                              mutedColor: muted,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _StatCard(
                              icon: Icons.workspace_premium_rounded,
                              iconColor: const Color(0xFFFFC800),
                              value: '${completedSessions.length}',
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

                // ── Friends Strip ──────────────────────────────────────
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Your friends',
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w900,
                            color: textPrimary,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _openFriends,
                        child: const Text(
                          'VIEW ALL',
                          style: TextStyle(
                            fontWeight: FontWeight.w900,
                            color: accentBlue,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                if (_loadingSocial)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_friends.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: cardBorder, width: 1.5),
                      ),
                      child: Text(
                        'No friends yet. Tap ADD FRIENDS to connect by ID.',
                        style: TextStyle(color: muted, fontSize: 14),
                      ),
                    ),
                  )
                else
                  SizedBox(
                    height: 178,
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      scrollDirection: Axis.horizontal,
                      itemCount: _friends.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (context, index) {
                        final f = _friends[index];
                        final name = f['display_name'] as String? ?? 'PageClock friend';
                        final photo = f['avatar_url'] as String?;
                        final validPhoto = photo != null && photo.startsWith('https://');
                        final last = DateTime.tryParse(f['last_seen_at'] as String? ?? '');
                        final online = f['show_online'] == true &&
                            last != null &&
                            DateTime.now().difference(last.toUtc()) <
                                const Duration(seconds: 100);
                        return Container(
                          width: 138,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: cardBorder, width: 1.5),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              CircleAvatar(
                                radius: 26,
                                backgroundColor: const Color(0xFFFF9600),
                                child: validPhoto
                                    ? ClipOval(
                                        child: Image.network(
                                          photo,
                                          width: 52,
                                          height: 52,
                                          fit: BoxFit.cover,
                                          webHtmlElementStrategy:
                                              WebHtmlElementStrategy.prefer,
                                          errorBuilder: (_, __, ___) => Text(
                                            _initials(name),
                                            style: const TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.w900,
                                              color: Color(0xFF131F24),
                                            ),
                                          ),
                                        ),
                                      )
                                    : Text(
                                        _initials(name),
                                        style: const TextStyle(
                                          fontSize: 18,
                                          fontWeight: FontWeight.w900,
                                          color: Color(0xFF131F24),
                                        ),
                                      ),
                              ),
                              Column(
                                children: [
                                  Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w800,
                                      color: textPrimary,
                                    ),
                                  ),
                                  Text(
                                    online ? 'Online now' : 'Offline',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: online ? const Color(0xFF58CC02) : muted,
                                    ),
                                  ),
                                ],
                              ),
                              SizedBox(
                                width: double.infinity,
                                height: 34,
                                child: FilledButton(
                                  onPressed: () => openFriendProfile(
                                    context,
                                    f['user_id'] as String,
                                  ),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: accentBlue,
                                    foregroundColor: const Color(0xFF131F24),
                                    padding: EdgeInsets.zero,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                  ),
                                  child: const Text(
                                    'VIEW',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),

                const SizedBox(height: 28),

                // ── Achievements ───────────────────────────────────────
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
                            for (int i = 0; i < visibleAchievements.length; i++) ...[
                              _AchievementRow(
                                data: visibleAchievements[i],
                                textColor: textPrimary,
                                mutedColor: muted,
                                trackColor: cardBorder,
                              ),
                              if (i < visibleAchievements.length - 1 || hiddenCount > 0)
                                Divider(height: 1, color: cardBorder),
                            ],
                            if (hiddenCount > 0)
                              InkWell(
                                borderRadius: const BorderRadius.vertical(
                                  bottom: Radius.circular(16),
                                ),
                                onTap: () => setState(
                                  () => _showAllAchievements = !_showAllAchievements,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 14,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _showAllAchievements
                                              ? 'Show less'
                                              : 'View $hiddenCount more',
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w800,
                                            color: textPrimary,
                                          ),
                                        ),
                                      ),
                                      Icon(
                                        _showAllAchievements
                                            ? Icons.keyboard_arrow_up_rounded
                                            : Icons.chevron_right_rounded,
                                        color: muted,
                                      ),
                                    ],
                                  ),
                                ),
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
      ),
    );
  }

  static int _nextTarget(int current, List<int> tiers) {
    for (final t in tiers) {
      if (current < t) return t;
    }
    return tiers.last;
  }
}

class _StatCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String value;
  final String label;
  final String? badge;
  final Color borderColor;
  final Color textColor;
  final Color mutedColor;

  const _StatCard({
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

class _AchievementData {
  final String title;
  final String subtitle;
  final int current;
  final List<int> tiers;
  final Color color;
  final IconData icon;
  final Color iconColor;

  const _AchievementData({
    required this.title,
    required this.subtitle,
    required this.current,
    required this.tiers,
    required this.color,
    required this.icon,
    required this.iconColor,
  });

  int get level {
    int lvl = 1;
    for (final t in tiers) {
      if (current >= t) lvl++;
    }
    return lvl.clamp(1, tiers.length);
  }

  int get target {
    for (final t in tiers) {
      if (current < t) return t;
    }
    return tiers.last;
  }

  double get progress => (current / target).clamp(0.0, 1.0);
}

class _AchievementRow extends StatelessWidget {
  final _AchievementData data;
  final Color textColor;
  final Color mutedColor;
  final Color trackColor;

  const _AchievementRow({
    required this.data,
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
              color: data.color,
              borderRadius: BorderRadius.circular(14),
              boxShadow: [
                BoxShadow(
                  color: data.color.withOpacity(.35),
                  offset: const Offset(0, 4),
                  blurRadius: 0,
                ),
              ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(data.icon, color: data.iconColor, size: 32),
                const SizedBox(height: 6),
                Text(
                  'LEVEL ${data.level}',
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
                  data.title,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w900,
                    color: textColor,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  data.subtitle,
                  style: TextStyle(fontSize: 13, color: mutedColor),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value: data.progress,
                          minHeight: 12,
                          backgroundColor: trackColor,
                          valueColor: const AlwaysStoppedAnimation(Color(0xFFFFC800)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '${data.current}/${data.target}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: mutedColor,
                      ),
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
