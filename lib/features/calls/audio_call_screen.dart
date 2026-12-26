import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart';

import 'call_controller.dart';
import 'call_visuals.dart';

/// Convenience wrapper matching the existing signature used by `FriendChatScreen`.
Future<void> openAudioCallScreen(
  BuildContext context, {
  required String peerId,
  required String peerName,
  String? peerAvatarUrl,
  String? incomingRoomName,
  String? incomingCallId,
}) {
  return CallController.instance.startOrJoinCall(
    context: context,
    peerId: peerId,
    peerName: peerName,
    peerAvatarUrl: peerAvatarUrl,
    incomingRoomName: incomingRoomName,
    incomingCallId: incomingCallId,
  );
}

/// Lightweight, 2026-grade reactive view over [CallController.instance].
///
/// Minimizing pops only this route — the live LiveKit `Room`, timers, and
/// audio pipeline remain alive inside `CallController.instance`.
class AudioCallScreen extends StatelessWidget {
  const AudioCallScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final ctrl = CallController.instance;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape):
            ctrl.minimizeCallScreen,
        const SingleActivator(LogicalKeyboardKey.keyM): ctrl.toggleMute,
      },
      child: Focus(
        autofocus: true,
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) ctrl.minimizeCallScreen();
          },
          child: AnimatedBuilder(
            animation: ctrl,
            builder: (context, _) {
              final accent = ctrl.phase == CallPhase.reconnecting
                  ? const Color(0xFFF59E0B)
                  : ctrl.isConnected
                      ? CallTheme.emerald
                      : CallTheme.accent;
              final quality = ctrl.worstQuality;
              final showSignalWarning =
                  quality == ConnectionQuality.poor ||
                  quality == ConnectionQuality.lost;

              return Scaffold(
                backgroundColor: CallTheme.bg,
                body: CallAmbientBackdrop(
                  avatarUrl: ctrl.peerAvatarUrl,
                  tint: accent,
                  child: SafeArea(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final isCompactHeight = constraints.maxHeight < 520;
                        final avatarSize = isCompactHeight ? 92.0 : 128.0;

                        return CustomScrollView(
                          physics: const ClampingScrollPhysics(),
                          slivers: [
                            SliverFillRemaining(
                              hasScrollBody: false,
                              child: Column(
                                children: [
                                  // Calm top chrome
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        _GlassIconPill(
                                          icon: Icons.keyboard_arrow_down_rounded,
                                          semanticLabel: 'Minimize call',
                                          onTap: () {
                                            HapticFeedback.selectionClick();
                                            ctrl.minimizeCallScreen();
                                          },
                                        ),
                                        const SizedBox(width: 10),
                                        const Icon(
                                          Icons.lock_outline_rounded,
                                          size: 13,
                                          color: Colors.white54,
                                        ),
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            ctrl.isConnected
                                                ? 'Private audio'
                                                : 'PageClock Audio',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: Colors.white60,
                                            ),
                                          ),
                                        ),
                                        const Spacer(),
                                        _MinimalSignalIndicator(
                                          quality: quality,
                                          expanded: showSignalWarning,
                                        ),
                                      ],
                                    ),
                                  ),

                                  if (ctrl.needsAudioUnlock)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 4,
                                      ),
                                      child: _GlassChipBanner(
                                        icon: Icons.volume_up_rounded,
                                        label: 'Tap to enable call audio',
                                        color: CallTheme.accent,
                                        onTap: ctrl.unlockWebAudio,
                                      ),
                                    ),

                                  if (ctrl.showFsiTip)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 4,
                                      ),
                                      child: _GlassChipBanner(
                                        icon: Icons.fullscreen_rounded,
                                        label:
                                            'Enable full-screen incoming calls',
                                        color: CallTheme.accent,
                                        onTap: ctrl.requestFullScreenIntentTip,
                                      ),
                                    ),

                                  const Spacer(),

                                  // Fixed-size avatar stage (zero layout jitter!)
                                  CallAvatarStage(
                                    name: ctrl.peerName,
                                    avatarUrl: ctrl.peerAvatarUrl,
                                    accentColor: accent,
                                    isRinging: ctrl.isRingingOrCalling,
                                    isSpeaking:
                                        ctrl.isConnected && ctrl.peerSpeaking,
                                    avatarSize: avatarSize,
                                  ),

                                  SizedBox(height: isCompactHeight ? 12 : 20),

                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 24,
                                    ),
                                    child: Text(
                                      ctrl.peerName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: isCompactHeight ? 22 : 28,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.white,
                                        letterSpacing: -0.6,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),

                                  // Status / live tabular timer + speaking wave
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      if (ctrl.isConnected &&
                                          ctrl.peerSpeaking) ...[
                                        const VoiceWaveform(
                                          active: true,
                                          color: CallTheme.emerald,
                                          height: 14,
                                        ),
                                        const SizedBox(width: 8),
                                      ],
                                      Flexible(
                                        child: Text(
                                          ctrl.statusLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 17,
                                            fontWeight: FontWeight.w600,
                                            color: ctrl.isConnected
                                                ? Colors.white.withValues(
                                                    alpha: 0.92,
                                                  )
                                                : CallTheme.mutedText,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),

                                  if (ctrl.peerMuted) ...[
                                    const SizedBox(height: 10),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.white
                                            .withValues(alpha: 0.09),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                          color: Colors.white
                                              .withValues(alpha: 0.08),
                                        ),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.mic_off_rounded,
                                            size: 13,
                                            color: Colors.white70,
                                          ),
                                          SizedBox(width: 5),
                                          Text(
                                            'Peer muted',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: Colors.white70,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],

                                  const Spacer(flex: 2),

                                  // Frosted glass controls dock (overflow-safe on 320px!)
                                  Padding(
                                    padding: EdgeInsets.only(
                                      bottom: isCompactHeight ? 16 : 32,
                                      left: 16,
                                      right: 16,
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(36),
                                        child: BackdropFilter(
                                          filter: ImageFilter.blur(
                                            sigmaX: 20,
                                            sigmaY: 20,
                                          ),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 18,
                                              vertical: 14,
                                            ),
                                            decoration: BoxDecoration(
                                              color: CallTheme.dock
                                                  .withValues(alpha: 0.78),
                                              borderRadius:
                                                  BorderRadius.circular(36),
                                              border: Border.all(
                                                color: Colors.white
                                                    .withValues(alpha: 0.12),
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.35),
                                                  blurRadius: 28,
                                                  offset: const Offset(0, 12),
                                                ),
                                              ],
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                _DockControlButton(
                                                  icon: ctrl.muted
                                                      ? Icons.mic_off_rounded
                                                      : Icons.mic_rounded,
                                                  label: ctrl.muted
                                                      ? 'Unmute'
                                                      : 'Mute',
                                                  active: ctrl.muted,
                                                  onTap: () {
                                                    HapticFeedback.lightImpact();
                                                    ctrl.toggleMute();
                                                  },
                                                ),
                                                const SizedBox(width: 16),
                                                _DockControlButton(
                                                  icon: ctrl.noiseCancellation
                                                      ? Icons.auto_awesome_rounded
                                                      : Icons.graphic_eq_rounded,
                                                  label: ctrl.noiseCancellation
                                                      ? 'Noise off'
                                                      : 'Raw voice',
                                                  active:
                                                      ctrl.noiseCancellation,
                                                  onTap: () {
                                                    HapticFeedback.lightImpact();
                                                    ctrl.toggleNoiseCancellation();
                                                  },
                                                ),
                                                if (!kIsWeb) ...[
                                                  const SizedBox(width: 16),
                                                  _DockControlButton(
                                                    icon: ctrl.speakerOn
                                                        ? Icons.volume_up_rounded
                                                        : Icons.phone_in_talk_rounded,
                                                    label: ctrl.speakerOn
                                                        ? 'Speaker'
                                                        : 'Earpiece',
                                                    active: ctrl.speakerOn,
                                                    onTap: () {
                                                      HapticFeedback.lightImpact();
                                                      ctrl.toggleSpeaker();
                                                    },
                                                  ),
                                                ],
                                                const SizedBox(width: 20),
                                                _DockControlButton(
                                                  icon: Icons.call_end_rounded,
                                                  label: 'End',
                                                  active: false,
                                                  destructive: true,
                                                  onTap: () {
                                                    HapticFeedback.mediumImpact();
                                                    ctrl.hangUp();
                                                  },
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _GlassIconPill extends StatelessWidget {
  const _GlassIconPill({
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: semanticLabel,
      child: Material(
        color: Colors.white.withValues(alpha: 0.1),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 48,
            height: 48,
            child: Icon(icon, color: Colors.white, size: 24),
          ),
        ),
      ),
    );
  }
}

class _GlassChipBanner extends StatelessWidget {
  const _GlassChipBanner({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: CallTheme.dock.withValues(alpha: 0.85),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.35)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MinimalSignalIndicator extends StatelessWidget {
  const _MinimalSignalIndicator({
    required this.quality,
    required this.expanded,
  });

  final ConnectionQuality quality;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final (int bars, Color color, String label) = switch (quality) {
      ConnectionQuality.excellent => (4, CallTheme.emerald, 'Strong'),
      ConnectionQuality.good => (3, const Color(0xFF4ADE80), 'Good'),
      ConnectionQuality.poor => (2, CallTheme.amber, 'Weak'),
      ConnectionQuality.lost => (1, CallTheme.danger, 'Poor'),
      ConnectionQuality.unknown => (2, CallTheme.mutedText, 'Checking'),
    };

    return Semantics(
      label: 'Network quality $label',
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        padding: EdgeInsets.symmetric(
          horizontal: expanded ? 10 : 8,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          color: expanded
              ? color.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: expanded
                ? color.withValues(alpha: 0.4)
                : Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 12,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: List.generate(4, (i) {
                  final active = i < bars;
                  return Container(
                    width: 2.5,
                    height: 4.0 + (i * 2.5),
                    margin: EdgeInsets.only(right: i < 3 ? 1.5 : 0),
                    decoration: BoxDecoration(
                      color: active
                          ? color
                          : Colors.white.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  );
                }),
              ),
            ),
            if (expanded) ...[
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DockControlButton extends StatefulWidget {
  const _DockControlButton({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final bool active;
  final bool destructive;
  final VoidCallback onTap;

  @override
  State<_DockControlButton> createState() => _DockControlButtonState();
}

class _DockControlButtonState extends State<_DockControlButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final size = widget.destructive ? 56.0 : 52.0;
    final bg = widget.destructive
        ? CallTheme.danger
        : (widget.active
            ? Colors.white
            : Colors.white.withValues(alpha: 0.1));
    final fg = widget.destructive
        ? Colors.white
        : (widget.active ? CallTheme.bg : Colors.white);

    return AnimatedScale(
      scale: _pressed ? 0.91 : 1.0,
      duration: const Duration(milliseconds: 110),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: widget.label,
            child: Material(
              color: bg,
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onHighlightChanged: (highlighted) {
                  if (_pressed != highlighted) {
                    setState(() => _pressed = highlighted);
                  }
                },
                onTap: widget.onTap,
                child: SizedBox(
                  width: size,
                  height: size,
                  child: Icon(
                    widget.icon,
                    color: fg,
                    size: widget.destructive ? 26 : 23,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            widget.label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: widget.destructive
                  ? const Color(0xFFFCA5A5)
                  : (widget.active ? Colors.white : Colors.white70),
            ),
          ),
        ],
      ),
    );
  }
}
