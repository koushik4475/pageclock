import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A quiet, reusable reading-desk illustration for the dashboard focus card.
///
/// It is drawn in Flutter rather than loaded from the network, so it stays
/// crisp on web, tablet and mobile and remains available offline.
class ReadingDeskArtwork extends StatelessWidget {
  final double width;
  final double height;
  final bool isDark;
  final ColorScheme? colorScheme;

  const ReadingDeskArtwork({
    super.key,
    this.width = 176,
    this.height = 144,
    required this.isDark,
    this.colorScheme,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveScheme = colorScheme ?? Theme.of(context).colorScheme;
    return SizedBox(
      width: width,
      height: height,
      child: ExcludeSemantics(
        child: CustomPaint(
          size: Size(width, height),
          painter: _ReadingDeskPainter(
            isDark: isDark,
            colorScheme: effectiveScheme,
          ),
        ),
      ),
    );
  }
}

class _ReadingDeskPainter extends CustomPainter {
  final bool isDark;
  final ColorScheme colorScheme;

  const _ReadingDeskPainter({
    required this.isDark,
    required this.colorScheme,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const baseWidth = 240.0;
    const baseHeight = 180.0;
    final scale = math.min(size.width / baseWidth, size.height / baseHeight);
    final dx = (size.width - baseWidth * scale) / 2;
    final dy = (size.height - baseHeight * scale) / 2;

    canvas.save();
    canvas.translate(dx, dy);
    canvas.scale(scale, scale);

    final primary = colorScheme.primary;
    final secondary = colorScheme.secondary;
    final tertiary = colorScheme.tertiary;
    final surface = colorScheme.surface;
    final onSurface = colorScheme.onSurface;

    final glow = primary.withOpacity(isDark ? 0.30 : 0.34);
    final leaf = Color.lerp(
      isDark ? const Color(0xFF5D8560) : const Color(0xFF5E844D),
      secondary,
      0.22,
    )!;
    final leafLight = Color.lerp(
      isDark ? const Color(0xFF8AA573) : const Color(0xFF8BA466),
      secondary,
      0.28,
    )!;
    final ink = Color.lerp(onSurface, surface, isDark ? 0.72 : 0.45)!;
    final cream = Color.lerp(
      isDark ? const Color(0xFFE8D9C5) : const Color(0xFFFFF5E8),
      surface,
      0.25,
    )!;

    // Scenic reading-hour backdrop: theme-harmonized horizon, layered mountains
    // and a softly glowing sun/moon. Self-contained and offline.
    final sceneRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(4, 5, 232, 164),
      const Radius.circular(18),
    );
    final skyTop = Color.lerp(
      surface,
      secondary,
      isDark ? 0.22 : 0.16,
    )!;
    final skyMid = Color.lerp(
      surface,
      primary,
      isDark ? 0.28 : 0.22,
    )!;
    final skyHorizon = Color.lerp(
      skyMid,
      primary,
      isDark ? 0.35 : 0.38,
    )!;
    final skyGlow = Color.lerp(
      skyHorizon,
      tertiary,
      0.30,
    )!;

    canvas.save();
    canvas.clipRRect(sceneRect);
    canvas.drawRRect(
      sceneRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [skyTop, skyMid, skyHorizon, skyGlow],
          stops: const [0, .42, .76, 1],
        ).createShader(const Rect.fromLTWH(4, 5, 232, 164)),
    );

    // Diffused sunset/moonlight glow behind the mountain ridge.
    final sunColor = Color.lerp(
      isDark ? const Color(0xFFFFD199) : const Color(0xFFFFF5D6),
      primary,
      0.22,
    )!;
    canvas.drawCircle(
      const Offset(167, 61),
      49,
      Paint()
        ..shader = RadialGradient(
          colors: [
            sunColor.withOpacity(0.60),
            sunColor.withOpacity(0.18),
            Colors.transparent,
          ],
        ).createShader(
          Rect.fromCircle(center: const Offset(167, 61), radius: 49),
        ),
    );
    canvas.drawCircle(
      const Offset(167, 61),
      22,
      Paint()..color = sunColor,
    );

    // Distant mountain silhouettes.
    final distantMountain = Color.lerp(
      skyMid,
      onSurface,
      isDark ? 0.18 : 0.22,
    )!;
    final distant = Path()
      ..moveTo(4, 119)
      ..lineTo(31, 91)
      ..lineTo(51, 105)
      ..lineTo(84, 69)
      ..lineTo(111, 100)
      ..lineTo(139, 78)
      ..lineTo(173, 111)
      ..lineTo(205, 83)
      ..lineTo(236, 108)
      ..lineTo(236, 169)
      ..lineTo(4, 169)
      ..close();
    canvas.drawPath(distant, Paint()..color = distantMountain);

    // Near ridge gives the scene depth without competing with the timer.
    final nearMountain = Color.lerp(
      surface,
      onSurface,
      isDark ? 0.12 : 0.34,
    )!;
    final near = Path()
      ..moveTo(4, 132)
      ..lineTo(42, 105)
      ..lineTo(72, 126)
      ..lineTo(112, 91)
      ..lineTo(145, 123)
      ..lineTo(180, 101)
      ..lineTo(211, 128)
      ..lineTo(236, 112)
      ..lineTo(236, 169)
      ..lineTo(4, 169)
      ..close();
    canvas.drawPath(near, Paint()..color = nearMountain);

    // A quiet foreground desk/horizon band.
    final deskTop = Color.lerp(nearMountain, primary, 0.20)!;
    final deskBottom = Color.lerp(nearMountain, surface, 0.28)!;
    canvas.drawRect(
      const Rect.fromLTWH(4, 139, 232, 30),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [deskTop, deskBottom],
        ).createShader(const Rect.fromLTWH(4, 139, 232, 30)),
    );

    if (isDark) {
      final star = Paint()..color = sunColor.withOpacity(.75);
      for (final point in const [
        Offset(28, 28),
        Offset(60, 42),
        Offset(119, 25),
        Offset(210, 31),
        Offset(226, 56),
      ]) {
        canvas.drawCircle(point, 1.25, star);
      }
    }
    canvas.restore();

    // Soft ambient glow, kept within the illustration so it never obscures text.
    canvas.drawCircle(
      const Offset(138, 72),
      92,
      Paint()
        ..shader = RadialGradient(
          colors: [glow, glow.withOpacity(0)],
        ).createShader(
          Rect.fromCircle(center: Offset(138, 72), radius: 92),
        ),
    );

    // Desk shadow.
    canvas.drawOval(
      const Rect.fromLTRB(12, 151, 225, 174),
      Paint()..color = Colors.black.withOpacity(isDark ? .20 : .09),
    );

    // Plant stems.
    final stems = Paint()
      ..color = leaf
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;
    final stemPath = Path()
      ..moveTo(190, 133)
      ..quadraticBezierTo(189, 91, 167, 48)
      ..moveTo(190, 133)
      ..quadraticBezierTo(190, 86, 206, 54)
      ..moveTo(190, 133)
      ..quadraticBezierTo(174, 102, 145, 83)
      ..moveTo(190, 133)
      ..quadraticBezierTo(209, 103, 224, 89)
      ..moveTo(190, 133)
      ..quadraticBezierTo(190, 76, 189, 34);
    canvas.drawPath(stemPath, stems);

    _drawLeaf(canvas, const Offset(164, 62), -.72, leaf, 34, 16);
    _drawLeaf(canvas, const Offset(176, 85), .52, leafLight, 31, 15);
    _drawLeaf(canvas, const Offset(205, 68), -.82, leafLight, 34, 16);
    _drawLeaf(canvas, const Offset(215, 101), .55, leaf, 29, 14);
    _drawLeaf(canvas, const Offset(149, 91), .40, leaf, 30, 14);
    _drawLeaf(canvas, const Offset(188, 45), -.10, leafLight, 30, 14);
    _drawLeaf(canvas, const Offset(197, 108), -.26, leafLight, 27, 13);

    // Rounded terracotta planter.
    final planterBody = Color.lerp(
      isDark ? const Color(0xFFB96B42) : const Color(0xFFC97A4D),
      primary,
      0.24,
    )!;
    final planterRim = Color.lerp(
      isDark ? const Color(0xFFD08A5A) : const Color(0xFFE4A06B),
      primary,
      0.24,
    )!;
    final planter = Path()
      ..moveTo(170, 119)
      ..lineTo(211, 119)
      ..lineTo(205, 158)
      ..quadraticBezierTo(204, 164, 197, 164)
      ..lineTo(184, 164)
      ..quadraticBezierTo(177, 164, 176, 158)
      ..close();
    canvas.drawPath(planter, Paint()..color = planterBody);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(167, 115, 47, 9),
        const Radius.circular(4),
      ),
      Paint()..color = planterRim,
    );
    canvas.drawLine(
      const Offset(181, 132),
      const Offset(180, 151),
      Paint()
        ..color = Colors.white.withOpacity(.18)
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );

    // A small stack of reading books, harmonized with the active ColorScheme.
    final bottomCover = Color.lerp(
      isDark ? const Color(0xFFB65B32) : const Color(0xFFC86B35),
      primary,
      0.38,
    )!;
    final bottomSpine = Color.lerp(bottomCover, Colors.black, 0.24)!;
    _drawBook(
      canvas,
      left: 14,
      top: 135,
      width: 136,
      height: 20,
      cover: bottomCover,
      page: cream,
      spine: bottomSpine,
    );
    final midCover = Color.lerp(
      isDark ? const Color(0xFFDED0B8) : const Color(0xFFE8D8C1),
      surface,
      0.25,
    )!;
    final midSpine = Color.lerp(midCover, onSurface, 0.22)!;
    _drawBook(
      canvas,
      left: 25,
      top: 114,
      width: 120,
      height: 20,
      cover: midCover,
      page: Color.lerp(cream, Colors.white, isDark ? 0.15 : 0.45)!,
      spine: midSpine,
    );
    final topCover = Color.lerp(
      isDark ? const Color(0xFF536779) : const Color(0xFF526B7B),
      secondary,
      0.35,
    )!;
    final topSpine = Color.lerp(topCover, Colors.black, 0.26)!;
    _drawBook(
      canvas,
      left: 39,
      top: 94,
      width: 95,
      height: 19,
      cover: topCover,
      page: cream,
      spine: topSpine,
    );

    // Fine book-spine details add texture without introducing fake labels.
    final detail = Paint()
      ..color = cream.withOpacity(.76)
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(51, 100), const Offset(51, 106), detail);
    canvas.drawLine(const Offset(62, 100), const Offset(112, 100), detail);
    canvas.drawLine(const Offset(35, 121), const Offset(35, 127), detail);
    canvas.drawLine(const Offset(47, 120), const Offset(128, 120), detail);
    canvas.drawLine(const Offset(25, 142), const Offset(25, 149), detail);
    canvas.drawLine(const Offset(39, 142), const Offset(137, 142), detail);

    // A small reading light grounded on the top book with a soft light cone.
    final lampMetal = Color.lerp(
      isDark ? const Color(0xFF77818B) : const Color(0xFF7D7469),
      onSurface,
      0.16,
    )!;
    final lampJoint = Color.lerp(lampMetal, Colors.white, 0.18)!;
    final lampShade = Color.lerp(
      isDark ? const Color(0xFFE4A65B) : const Color(0xFFF2B65F),
      primary,
      0.30,
    )!;
    // Soft diffused light cone fading into the book surface.
    canvas.drawPath(
      Path()
        ..moveTo(89, 66)
        ..quadraticBezierTo(102, 74, 114, 66)
        ..lineTo(126, 94)
        ..quadraticBezierTo(108, 92, 92, 94)
        ..close(),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            glow.withOpacity(0.55),
            glow.withOpacity(0.16),
            glow.withOpacity(0.0),
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(const Rect.fromLTWH(89, 66, 37, 28))
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    // Weighted lamp base grounded on top of the book stack (y = 94).
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(76, 89, 24, 5),
        const Radius.circular(2.5),
      ),
      Paint()..color = lampMetal,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(82, 87, 12, 3),
        const Radius.circular(1.5),
      ),
      Paint()..color = lampJoint,
    );
    final lampStem = Paint()
      ..color = lampMetal
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(88, 88), const Offset(105, 57), lampStem);
    canvas.drawCircle(
      const Offset(105, 56),
      4,
      Paint()..color = lampJoint,
    );
    final shade = Path()
      ..moveTo(81, 52)
      ..quadraticBezierTo(100, 35, 121, 49)
      ..lineTo(113, 66)
      ..quadraticBezierTo(99, 60, 88, 67)
      ..close();
    canvas.drawPath(shade, Paint()..color = lampShade);

    // Little highlight on the desk edge.
    canvas.drawLine(
      const Offset(14, 160),
      const Offset(225, 160),
      Paint()
        ..color = ink.withOpacity(.12)
        ..strokeWidth = 1.2
        ..strokeCap = StrokeCap.round,
    );

    canvas.restore();
  }

  void _drawLeaf(
    Canvas canvas,
    Offset center,
    double rotation,
    Color color,
    double width,
    double height,
  ) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(rotation);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: width, height: height),
      Paint()..color = color,
    );
    canvas.drawLine(
      Offset(-width * .34, 0),
      Offset(width * .34, 0),
      Paint()
        ..color = Colors.white.withOpacity(.27)
        ..strokeWidth = 1,
    );
    canvas.restore();
  }

  void _drawBook(
    Canvas canvas, {
    required double left,
    required double top,
    required double width,
    required double height,
    required Color cover,
    required Color page,
    required Color spine,
  }) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left + 2, top + 3, width, height),
        const Radius.circular(4),
      ),
      Paint()..color = Colors.black.withOpacity(isDark ? .20 : .10),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left, top, width, height - 3),
        const Radius.circular(4),
      ),
      Paint()..color = cover,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left + 5, top + 2, width - 10, height - 8),
        const Radius.circular(2),
      ),
      Paint()..color = page,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left + 2, top + height - 7, width - 4, 5),
        const Radius.circular(2),
      ),
      Paint()..color = spine,
    );
    canvas.drawLine(
      Offset(left + 8, top + 4),
      Offset(left + width - 9, top + 4),
      Paint()
        ..color = Colors.black.withOpacity(.07)
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(covariant _ReadingDeskPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.colorScheme != colorScheme;
}
