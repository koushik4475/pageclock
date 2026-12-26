import 'dart:ui';

import 'package:flutter/material.dart';

import 'call_service.dart';

/// Shared visual tokens for PageClock's Warm Branded Studio calling experience.
abstract final class CallTheme {
  static const Color bg = Color(0xFF0C1017);
  static const Color bgSoft = Color(0xFF131924);
  static const Color dock = Color(0xFF18202D);
  static const Color accent = Color(0xFFFF7A18);
  static const Color emerald = Color(0xFF22C55E);
  static const Color amber = Color(0xFFF59E0B);
  static const Color danger = Color(0xFFEF4444);
  static const Color mutedText = Color(0xFF94A3B8);
}

/// Atmospheric ambient backdrop: heavily blurred, dimmed peer avatar when
/// available, layered with a smooth state-tinted radial glow (warm orange while
/// ringing → calm emerald when connected).
class CallAmbientBackdrop extends StatelessWidget {
  const CallAmbientBackdrop({
    super.key,
    required this.avatarUrl,
    required this.tint,
    required this.child,
  });

  final String? avatarUrl;
  final Color tint;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final trimmed = avatarUrl?.trim();
    final hasAvatar = trimmed != null && trimmed.startsWith('https://');

    return ColoredBox(
      color: CallTheme.bg,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (hasAvatar)
            Positioned.fill(
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 54, sigmaY: 54),
                child: Opacity(
                  opacity: 0.28,
                  child: Image.network(
                    trimmed,
                    fit: BoxFit.cover,
                    webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          // Smooth animated ambient glow behind the avatar focal zone.
          Positioned.fill(
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: tint),
              duration: const Duration(milliseconds: 550),
              builder: (context, color, _) {
                final glow = (color ?? tint).withValues(alpha: 0.18);
                return DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -0.22),
                      radius: 0.95,
                      colors: [glow, Colors.transparent],
                    ),
                  ),
                );
              },
            ),
          ),
          // Subtle bottom-to-top vignette for crisp text & controls contrast.
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x660C1017),
                    Color(0x330C1017),
                    Color(0xB80C1017),
                  ],
                  stops: [0.0, 0.45, 1.0],
                ),
              ),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

/// Fixed-size avatar stage (`212×212`, zero layout jitter!) with staggered
/// `easeOutCubic` expanding ripple rings while ringing, transitioning smoothly
/// to a voice-reactive halo when connected and speaking.
class CallAvatarStage extends StatefulWidget {
  const CallAvatarStage({
    super.key,
    required this.name,
    required this.avatarUrl,
    required this.accentColor,
    required this.isRinging,
    required this.isSpeaking,
    this.avatarSize = 126,
  });

  final String name;
  final String? avatarUrl;
  final Color accentColor;
  final bool isRinging;
  final bool isSpeaking;
  final double avatarSize;

  @override
  State<CallAvatarStage> createState() => _CallAvatarStageState();
}

class _CallAvatarStageState extends State<CallAvatarStage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ripple;

  bool get _showRipples => widget.isRinging || widget.isSpeaking;

  @override
  void initState() {
    super.initState();
    _ripple = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    _syncRipple();
  }

  @override
  void didUpdateWidget(covariant CallAvatarStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRipple();
  }

  void _syncRipple() {
    if (_showRipples) {
      if (!_ripple.isAnimating) {
        _ripple.repeat();
      }
    } else if (_ripple.isAnimating) {
      _ripple.stop();
    }
  }

  @override
  void dispose() {
    _ripple.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stageSize = widget.avatarSize + 86;
    final showRipples = widget.isRinging || widget.isSpeaking;

    return SizedBox(
      width: stageSize,
      height: stageSize,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (showRipples)
            AnimatedBuilder(
              animation: _ripple,
              builder: (context, _) {
                return Stack(
                  alignment: Alignment.center,
                  children: List.generate(3, (index) {
                    final raw = (_ripple.value + index / 3.0) % 1.0;
                    final eased = Curves.easeOutCubic.transform(raw);
                    final diameter = widget.avatarSize + 10 + (eased * 74);
                    final alpha = (1.0 - eased) * (widget.isSpeaking ? 0.34 : 0.24);
                    return Container(
                      width: diameter,
                      height: diameter,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: widget.accentColor.withValues(alpha: alpha),
                          width: widget.isSpeaking ? 2.5 : 1.8,
                        ),
                        color: widget.accentColor
                            .withValues(alpha: alpha * 0.22),
                      ),
                    );
                  }),
                );
              },
            ),
          AnimatedContainer(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOut,
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: widget.accentColor.withValues(
                  alpha: widget.isSpeaking ? 0.9 : 0.45,
                ),
                width: widget.isSpeaking ? 3.2 : 2.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: widget.accentColor.withValues(
                    alpha: widget.isSpeaking ? 0.38 : 0.16,
                  ),
                  blurRadius: widget.isSpeaking ? 36 : 22,
                  spreadRadius: widget.isSpeaking ? 4 : 1,
                ),
              ],
            ),
            child: CallAvatarCircle(
              name: widget.name,
              avatarUrl: widget.avatarUrl,
              size: widget.avatarSize,
            ),
          ),
        ],
      ),
    );
  }
}

/// Deterministic tonal avatar circle with CORS-safe Web image, loading shimmer,
/// and emoji-safe initials fallback.
class CallAvatarCircle extends StatelessWidget {
  const CallAvatarCircle({
    super.key,
    required this.name,
    required this.avatarUrl,
    required this.size,
  });

  final String name;
  final String? avatarUrl;
  final double size;

  Color _toneFor(String seed) {
    const palette = [
      Color(0xFF2B4C7E),
      Color(0xFF6B3F69),
      Color(0xFF2D6A4F),
      Color(0xFF8C4A27),
      Color(0xFF3E4C59),
      Color(0xFF5A3D7A),
    ];
    var h = 0;
    for (final r in seed.runes) {
      h = (h * 31 + r) & 0x7fffffff;
    }
    return palette[h % palette.length];
  }

  @override
  Widget build(BuildContext context) {
    final trimmed = avatarUrl?.trim();
    final hasAvatar = trimmed != null && trimmed.startsWith('https://');
    final fallback = ColoredBox(
      color: _toneFor(name),
      child: Center(
        child: Text(
          callInitialsOf(name),
          style: TextStyle(
            fontSize: size * 0.34,
            fontWeight: FontWeight.w800,
            color: Colors.white,
            letterSpacing: -0.5,
          ),
        ),
      ),
    );

    return ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: hasAvatar
            ? Image.network(
                trimmed,
                width: size,
                height: size,
                fit: BoxFit.cover,
                webHtmlElementStrategy: WebHtmlElementStrategy.prefer,
                loadingBuilder: (context, child, progress) =>
                    progress == null ? child : fallback,
                errorBuilder: (_, __, ___) => fallback,
              )
            : fallback,
      ),
    );
  }
}

/// Compact 3-bar animated voice activity equalizer.
class VoiceWaveform extends StatefulWidget {
  const VoiceWaveform({
    super.key,
    required this.active,
    this.color = CallTheme.emerald,
    this.height = 14,
  });

  final bool active;
  final Color color;
  final double height;

  @override
  State<VoiceWaveform> createState() => _VoiceWaveformState();
}

class _VoiceWaveformState extends State<VoiceWaveform>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant VoiceWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    if (widget.active) {
      if (!_ctrl.isAnimating) {
        _ctrl.repeat(reverse: true);
      }
    } else if (_ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, __) {
        final t = _ctrl.value;
        final fracs = widget.active
            ? [0.45 + 0.55 * t, 1.0 - 0.55 * t, 0.35 + 0.65 * ((t + 0.5) % 1.0)]
            : [0.3, 0.45, 0.3];
        return SizedBox(
          height: widget.height,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: List.generate(3, (i) {
              return Container(
                width: 2.8,
                height: (widget.height * fracs[i]).clamp(3.0, widget.height),
                margin: EdgeInsets.only(right: i < 2 ? 2 : 0),
                decoration: BoxDecoration(
                  color: widget.color,
                  borderRadius: BorderRadius.circular(2),
                ),
              );
            }),
          ),
        );
      },
    );
  }
}
