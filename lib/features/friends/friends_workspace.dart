import 'package:flutter/material.dart';

/// Responsive Option 4 (Minimalist Linear / Apple) split workspace.
/// - Phone (< 800px): full-screen directory or conversation with back navigation.
/// - Desktop / MacBook Safari (>= 800px): airy hairline-bordered two-pane layout.
class FriendsWorkspace extends StatelessWidget {
  const FriendsWorkspace({
    super.key,
    required this.directory,
    this.conversation,
    required this.onClose,
  });

  final Widget directory;
  final Widget? conversation;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final panelBg = isDark ? const Color(0xFF0D1117) : Theme.of(context).colorScheme.surface;
    final hairline = isDark ? const Color(0xFF21262D) : Theme.of(context).colorScheme.outlineVariant;
    final muted = isDark ? const Color(0xFF8B949E) : Theme.of(context).colorScheme.onSurfaceVariant;

    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth < 800) {
          if (conversation == null) {
            return SafeArea(top: false, child: directory);
          }
          return PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) onClose();
            },
            child: SafeArea(top: false, bottom: false, child: conversation!),
          );
        }

        final sidebarWidth = box.maxWidth >= 1120 ? 372.0 : 320.0;
        return SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1440),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                child: Material(
                  color: panelBg,
                  clipBehavior: Clip.antiAlias,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: hairline, width: 1),
                  ),
                  child: Row(
                    children: [
                      SizedBox(width: sidebarWidth, child: directory),
                      VerticalDivider(width: 1, thickness: 1, color: hairline),
                      Expanded(
                        child: conversation ??
                            Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 56,
                                    height: 56,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(color: hairline),
                                    ),
                                    child: Icon(Icons.forum_outlined, size: 24, color: muted),
                                  ),
                                  const SizedBox(height: 14),
                                  Text(
                                    'Select a friend to start chatting',
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                      color: muted,
                                      letterSpacing: -0.2,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Private messages stay between you and your friend.',
                                    style: TextStyle(fontSize: 12, color: muted.withOpacity(.75)),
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
        );
      },
    );
  }
}
