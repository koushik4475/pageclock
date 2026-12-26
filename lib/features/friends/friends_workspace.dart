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
    final cs = Theme.of(context).colorScheme;
    final panelBg = cs.surface;
    final hairline = cs.outlineVariant;
    final muted = cs.onSurfaceVariant;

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
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: panelBg,
                  border: Border(
                    top: BorderSide(color: hairline, width: 1),
                  ),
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
                                  style: TextStyle(fontSize: 12, color: muted.withValues(alpha: 0.75)),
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
        );
      },
    );
  }
}
