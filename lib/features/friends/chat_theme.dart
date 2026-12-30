import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Curated WhatsApp-style chat themes (strictly local to each user).
/// Never alters the recipient's screen; auto-selects high-contrast text inks.
class ChatThemePreset {
  const ChatThemePreset({
    required this.id,
    required this.name,
    required this.pattern,
    this.lightBackground,
    this.darkBackground,
    this.lightOutgoing,
    this.darkOutgoing,
    this.lightIncoming,
    this.darkIncoming,
    required this.swatch,
  });

  final String id;
  final String name;
  final ChatWallpaperPattern pattern;
  final Color? lightBackground;
  final Color? darkBackground;
  final Color? lightOutgoing;
  final Color? darkOutgoing;
  final Color? lightIncoming;
  final Color? darkIncoming;
  final Color swatch;

  static const String defaultId = 'default';

  static const List<ChatThemePreset> presets = [
    ChatThemePreset(
      id: 'default',
      name: 'Default',
      pattern: ChatWallpaperPattern.none,
      swatch: Color(0xFF1C75BC),
    ),
    ChatThemePreset(
      id: 'emerald',
      name: 'Emerald',
      pattern: ChatWallpaperPattern.dots,
      lightBackground: Color(0xFFEDEAE1),
      darkBackground: Color(0xFF0B141A),
      lightOutgoing: Color(0xFFD9FDD3),
      darkOutgoing: Color(0xFF005C4B),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF202C33),
      swatch: Color(0xFF16A34A),
    ),
    ChatThemePreset(
      id: 'ocean',
      name: 'Ocean',
      pattern: ChatWallpaperPattern.dots,
      lightBackground: Color(0xFFE6F1F8),
      darkBackground: Color(0xFF0A1622),
      lightOutgoing: Color(0xFF0369A1),
      darkOutgoing: Color(0xFF075985),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF15293B),
      swatch: Color(0xFF0369A1),
    ),
    ChatThemePreset(
      id: 'lavender',
      name: 'Lavender',
      pattern: ChatWallpaperPattern.grid,
      lightBackground: Color(0xFFF3EEFA),
      darkBackground: Color(0xFF141021),
      lightOutgoing: Color(0xFF6D28D9),
      darkOutgoing: Color(0xFF5B21B6),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF231D36),
      swatch: Color(0xFF7C3AED),
    ),
    ChatThemePreset(
      id: 'amber',
      name: 'Warm Amber',
      pattern: ChatWallpaperPattern.grid,
      lightBackground: Color(0xFFFBF3E4),
      darkBackground: Color(0xFF19140E),
      lightOutgoing: Color(0xFFC2410C),
      darkOutgoing: Color(0xFF9A3412),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF2B2219),
      swatch: Color(0xFFEA580C),
    ),
    ChatThemePreset(
      id: 'slate',
      name: 'Midnight',
      pattern: ChatWallpaperPattern.diagonal,
      lightBackground: Color(0xFFF1F5F9),
      darkBackground: Color(0xFF0F1115),
      lightOutgoing: Color(0xFF334155),
      darkOutgoing: Color(0xFF27303F),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF1A1F28),
      swatch: Color(0xFF475569),
    ),
    ChatThemePreset(
      id: 'rose',
      name: 'Rose',
      pattern: ChatWallpaperPattern.dots,
      lightBackground: Color(0xFFFDF0F4),
      darkBackground: Color(0xFF1A0F14),
      lightOutgoing: Color(0xFFBE185D),
      darkOutgoing: Color(0xFF9D174D),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF2C1B23),
      swatch: Color(0xFFDB2777),
    ),
    ChatThemePreset(
      id: 'forest',
      name: 'Forest',
      pattern: ChatWallpaperPattern.diagonal,
      lightBackground: Color(0xFFEAF3EC),
      darkBackground: Color(0xFF0D1712),
      lightOutgoing: Color(0xFF166534),
      darkOutgoing: Color(0xFF14532D),
      lightIncoming: Color(0xFFFFFFFF),
      darkIncoming: Color(0xFF1A2920),
      swatch: Color(0xFF15803D),
    ),
  ];

  static ChatThemePreset byId(String? id) {
    if (id == null || id.isEmpty) return presets.first;
    return presets.firstWhere((p) => p.id == id, orElse: () => presets.first);
  }

  Color resolveBackground(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return (isDark ? darkBackground : lightBackground) ??
        theme.scaffoldBackgroundColor;
  }

  Color resolveOutgoing(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return (isDark ? darkOutgoing : lightOutgoing) ?? theme.colorScheme.primary;
  }

  Color resolveIncoming(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return (isDark ? darkIncoming : lightIncoming) ??
        theme.colorScheme.surfaceContainerHighest;
  }

  Color resolveOnOutgoing(ThemeData theme) {
    final bg = resolveOutgoing(theme);
    return ThemeData.estimateBrightnessForColor(bg) == Brightness.dark
        ? Colors.white
        : const Color(0xFF111B21);
  }

  Color resolveOnIncoming(ThemeData theme) {
    final bg = resolveIncoming(theme);
    return ThemeData.estimateBrightnessForColor(bg) == Brightness.dark
        ? Colors.white
        : const Color(0xFF111B21);
  }

  Color resolvePatternTint(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return isDark
        ? Colors.white.withValues(alpha: 0.045)
        : Colors.black.withValues(alpha: 0.055);
  }
}

enum ChatWallpaperPattern { none, dots, grid, diagonal }

/// Lightweight procedural wallpaper background (zero image bloat, 60fps on Android & Web).
class ChatWallpaperBackground extends StatelessWidget {
  const ChatWallpaperBackground({
    super.key,
    required this.preset,
    required this.child,
  });

  final ChatThemePreset preset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bg = preset.resolveBackground(theme);
    final tint = preset.resolvePatternTint(theme);
    return ColoredBox(
      color: bg,
      child: preset.pattern == ChatWallpaperPattern.none
          ? child
          : RepaintBoundary(
              child: ClipRect(
                child: CustomPaint(
                  painter:
                      _WallpaperPainter(pattern: preset.pattern, color: tint),
                  child: child,
                ),
              ),
            ),
    );
  }
}

class _WallpaperPainter extends CustomPainter {
  const _WallpaperPainter({required this.pattern, required this.color});
  final ChatWallpaperPattern pattern;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0;

    switch (pattern) {
      case ChatWallpaperPattern.none:
        break;
      case ChatWallpaperPattern.dots:
        const step = 22.0;
        for (double y = step / 2; y < size.height; y += step) {
          for (double x = step / 2; x < size.width; x += step) {
            canvas.drawCircle(Offset(x, y), 1.3, paint);
          }
        }
      case ChatWallpaperPattern.grid:
        const step = 26.0;
        for (double y = 0; y < size.height; y += step) {
          canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
        }
        for (double x = 0; x < size.width; x += step) {
          canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
        }
      case ChatWallpaperPattern.diagonal:
        const step = 20.0;
        for (double i = -size.height; i < size.width + size.height; i += step) {
          canvas.drawLine(
            Offset(i, 0),
            Offset(i + size.height, size.height),
            paint,
          );
        }
    }
  }

  @override
  bool shouldRepaint(covariant _WallpaperPainter oldDelegate) =>
      oldDelegate.pattern != pattern || oldDelegate.color != color;
}

/// Persistent local store for chat themes & per-friend notification mute.
class ChatLocalPreferences {
  ChatLocalPreferences._();

  static const _defaultThemeKey = 'pageclock_chat_theme_default';
  static const _mutedFriendsKey = 'pageclock_muted_friends_v1';
  static String _friendThemeKey(String friendId) =>
      'pageclock_chat_theme_friend_$friendId';

  static Future<ChatThemePreset> loadThemeForFriend(String friendId) async {
    final prefs = await SharedPreferences.getInstance();
    final specific = prefs.getString(_friendThemeKey(friendId));
    if (specific != null && specific.isNotEmpty) {
      return ChatThemePreset.byId(specific);
    }
    return ChatThemePreset.byId(prefs.getString(_defaultThemeKey));
  }

  static Future<void> setThemeForFriend(String friendId, String themeId) async {
    final prefs = await SharedPreferences.getInstance();
    // Always store explicitly so a user can pick Default for one friend even
    // when the global default is another preset. Use clearFriendOverride to reset.
    await prefs.setString(_friendThemeKey(friendId), themeId);
  }

  static Future<void> setDefaultTheme(String themeId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_defaultThemeKey, themeId);
  }

  static Future<void> clearFriendOverride(String friendId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_friendThemeKey(friendId));
  }

  static Future<bool> isFriendMuted(String friendId) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(_mutedFriendsKey) ?? const [];
    return list.contains(friendId);
  }

  static Future<void> setFriendMuted(String friendId, bool muted) async {
    final prefs = await SharedPreferences.getInstance();
    final set = (prefs.getStringList(_mutedFriendsKey) ?? const []).toSet();
    if (muted) {
      set.add(friendId);
    } else {
      set.remove(friendId);
    }
    await prefs.setStringList(_mutedFriendsKey, set.toList());
  }
}

/// Interactive WhatsApp-style Chat Theme Picker with live mini-chat preview.
Future<ChatThemePreset?> showChatThemePickerSheet({
  required BuildContext context,
  required String friendId,
  required String friendName,
  required ChatThemePreset current,
}) {
  return showModalBottomSheet<ChatThemePreset>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => _ChatThemePickerContent(
      friendId: friendId,
      friendName: friendName,
      initial: current,
    ),
  );
}

class _ChatThemePickerContent extends StatefulWidget {
  const _ChatThemePickerContent({
    required this.friendId,
    required this.friendName,
    required this.initial,
  });

  final String friendId;
  final String friendName;
  final ChatThemePreset initial;

  @override
  State<_ChatThemePickerContent> createState() =>
      _ChatThemePickerContentState();
}

class _ChatThemePickerContentState extends State<_ChatThemePickerContent> {
  late ChatThemePreset _selected = widget.initial;
  bool _applyAll = false;
  bool _saving = false;

  Future<void> _save({bool reset = false}) async {
    if (_saving) return;
    setState(() => _saving = true);
    final chosen = reset ? ChatThemePreset.presets.first : _selected;
    if (reset) {
      await ChatLocalPreferences.clearFriendOverride(widget.friendId);
      if (_applyAll) {
        await ChatLocalPreferences.setDefaultTheme(ChatThemePreset.defaultId);
      }
      final resolved =
          await ChatLocalPreferences.loadThemeForFriend(widget.friendId);
      if (mounted) Navigator.pop(context, resolved);
      return;
    } else if (_applyAll) {
      await ChatLocalPreferences.setDefaultTheme(chosen.id);
      await ChatLocalPreferences.clearFriendOverride(widget.friendId);
    } else {
      await ChatLocalPreferences.setThemeForFriend(widget.friendId, chosen.id);
    }
    if (mounted) Navigator.pop(context, chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final outBg = _selected.resolveOutgoing(theme);
    final outFg = _selected.resolveOnOutgoing(theme);
    final inBg = _selected.resolveIncoming(theme);
    final inFg = _selected.resolveOnIncoming(theme);

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Chat theme',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _saving ? null : () => _save(reset: true),
                  child: const Text('Reset'),
                ),
              ],
            ),
            Text(
              'Only visible on your device.',
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            // Live mini-chat preview
            ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Container(
                height: 124,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: ChatWallpaperBackground(
                  preset: _selected,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: inBg,
                              borderRadius: const BorderRadius.only(
                                topLeft: Radius.circular(14),
                                topRight: Radius.circular(14),
                                bottomRight: Radius.circular(14),
                                bottomLeft: Radius.circular(4),
                              ),
                            ),
                            child: Text(
                              'Ready for a reading sprint?',
                              style: TextStyle(fontSize: 13, color: inFg),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: outBg,
                              borderRadius: const BorderRadius.only(
                                topLeft: Radius.circular(14),
                                topRight: Radius.circular(14),
                                bottomLeft: Radius.circular(14),
                                bottomRight: Radius.circular(4),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'Starting now!',
                                  style: TextStyle(fontSize: 13, color: outFg),
                                ),
                                const SizedBox(width: 5),
                                Icon(
                                  Icons.done_all_rounded,
                                  size: 13,
                                  color: outFg.withValues(alpha: 0.9),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final preset in ChatThemePreset.presets)
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => setState(() => _selected = preset),
                    child: Container(
                      width: 74,
                      padding: const EdgeInsets.symmetric(
                        vertical: 10,
                        horizontal: 6,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: _selected.id == preset.id
                              ? colors.primary
                              : colors.outlineVariant,
                          width: _selected.id == preset.id ? 2 : 1,
                        ),
                        color: _selected.id == preset.id
                            ? colors.primaryContainer.withValues(alpha: 0.35)
                            : colors.surfaceContainerLow,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: preset.swatch,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.6),
                                width: 1.5,
                              ),
                            ),
                            child: _selected.id == preset.id
                                ? const Icon(
                                    Icons.check_rounded,
                                    size: 16,
                                    color: Colors.white,
                                  )
                                : null,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            preset.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _applyAll,
              onChanged: (v) => setState(() => _applyAll = v ?? false),
              title: const Text(
                'Set as default for all chats',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              controlAffinity: ListTileControlAffinity.leading,
            ),
            const SizedBox(height: 6),
            FilledButton(
              onPressed: _saving ? null : () => _save(),
              child: Text(
                _applyAll ? 'Apply to all chats' : 'Apply to ${widget.friendName}',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
