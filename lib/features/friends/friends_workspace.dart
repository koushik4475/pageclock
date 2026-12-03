import 'package:flutter/material.dart';

/// Keeps the contact directory visible alongside the active chat on wide screens.
class FriendsWorkspace extends StatelessWidget {
  const FriendsWorkspace({super.key, required this.directory, this.conversation, required this.onClose});
  final Widget directory;
  final Widget? conversation;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    if (box.maxWidth < 840) {
      if (conversation == null) return directory;
      return PopScope(canPop: false, onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onClose();
      }, child: conversation!);
    }
    final colors = Theme.of(context).colorScheme;
    return Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1440),
      child: Padding(padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Material(color: colors.surface, clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: colors.outlineVariant)),
          child: Row(children: [
            SizedBox(width: box.maxWidth >= 1100 ? 370 : 320, child: directory),
            const VerticalDivider(width: 1),
            Expanded(child: conversation ?? const Center(child: Column(mainAxisSize: MainAxisSize.min,
              children: [Icon(Icons.forum_outlined, size: 42), SizedBox(height: 12),
                Text('Select a friend to open a conversation')]))),
          ]),
        ),
      ),
    ));
  });
}
