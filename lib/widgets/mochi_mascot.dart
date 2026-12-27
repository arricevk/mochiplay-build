import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// The MochiPlay mascot: a soft mochi blob with a sprout on its head and
/// a play button on its belly. Drawn entirely with CustomPainter so it
/// stays crisp at any size and needs no image assets.
class MochiMascot extends StatelessWidget {
  const MochiMascot({super.key, this.size = 96, this.sleepy = false});
  final double size;
  final bool sleepy;

  @override
  Widget build(BuildContext context) {
    // v0.9: in-app logo synced with the launcher icon artwork.
    if (!sleepy) {
      return Image.asset(
        'assets/logo.png',
        width: size,
        height: size,
        fit: BoxFit.contain,
      );
    }
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _MochiPainter(sleepy: sleepy)),
    );
  }
}

class _MochiPainter extends CustomPainter {
  _MochiPainter({required this.sleepy});
  final bool sleepy;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w / 2;

    // Soft shadow
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx, h * 0.92),
        width: w * 0.62,
        height: h * 0.09,
      ),
      Paint()..color = Colors.black.withValues(alpha: 0.10),
    );

    // Body: squashed rounded blob
    final body = Path()
      ..moveTo(cx - w * 0.40, h * 0.88)
      ..cubicTo(cx - w * 0.46, h * 0.52, cx - w * 0.34, h * 0.22, cx, h * 0.20)
      ..cubicTo(
        cx + w * 0.34,
        h * 0.22,
        cx + w * 0.46,
        h * 0.52,
        cx + w * 0.40,
        h * 0.88,
      )
      ..quadraticBezierTo(cx, h * 0.96, cx - w * 0.40, h * 0.88)
      ..close();
    final bodyPaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFFFFEFB), Color(0xFFFFE9DC)],
      ).createShader(Rect.fromLTWH(0, 0, w, h));
    canvas.drawPath(body, bodyPaint);
    canvas.drawPath(
      body,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.016
        ..color = MochiColors.peach.withValues(alpha: 0.82),
    );

    // Sprout on head
    final stemPaint = Paint()
      ..color = const Color(0xFF58C79B)
      ..strokeWidth = w * 0.028
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    canvas.drawLine(Offset(cx, h * 0.21), Offset(cx, h * 0.10), stemPaint);
    final leafPaint = Paint()..color = const Color(0xFF7EDDB4);
    for (final dir in [-1.0, 1.0]) {
      canvas.save();
      canvas.translate(cx, h * 0.10);
      canvas.rotate(dir * 0.7);
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(dir * w * 0.085, 0),
          width: w * 0.19,
          height: h * 0.085,
        ),
        leafPaint,
      );
      canvas.restore();
    }

    // Cheeks
    final cheekPaint = Paint()
      ..color = MochiColors.coral.withValues(alpha: 0.45);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx - w * 0.24, h * 0.56),
        width: w * 0.15,
        height: h * 0.075,
      ),
      cheekPaint,
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx + w * 0.24, h * 0.56),
        width: w * 0.15,
        height: h * 0.075,
      ),
      cheekPaint,
    );

    // Eyes
    final eyePaint = Paint()
      ..color = MochiColors.ink
      ..strokeWidth = w * 0.030
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    if (sleepy) {
      for (final dir in [-1.0, 1.0]) {
        final ex = cx + dir * w * 0.15;
        canvas.drawArc(
          Rect.fromCenter(
            center: Offset(ex, h * 0.47),
            width: w * 0.11,
            height: h * 0.07,
          ),
          math.pi * 0.15,
          math.pi * 0.7,
          false,
          eyePaint,
        );
      }
    } else {
      final fill = Paint()..color = MochiColors.ink;
      for (final dir in [-1.0, 1.0]) {
        final ex = cx + dir * w * 0.15;
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset(ex, h * 0.48),
            width: w * 0.055,
            height: h * 0.085,
          ),
          fill,
        );
        canvas.drawCircle(
          Offset(ex + w * 0.012, h * 0.455),
          w * 0.014,
          Paint()..color = Colors.white,
        );
      }
    }

    // Mouth: tiny "w" cat mouth
    final mouth = Path()
      ..moveTo(cx - w * 0.055, h * 0.565)
      ..quadraticBezierTo(cx - w * 0.028, h * 0.595, cx, h * 0.565)
      ..quadraticBezierTo(cx + w * 0.028, h * 0.595, cx + w * 0.055, h * 0.565);
    canvas.drawPath(mouth, eyePaint..strokeWidth = w * 0.022);

    // Play button on belly
    final bellyCenter = Offset(cx, h * 0.76);
    canvas.drawCircle(
      bellyCenter,
      w * 0.115,
      Paint()
        ..shader = const LinearGradient(
          colors: [MochiColors.coral, MochiColors.peach],
        ).createShader(Rect.fromCircle(center: bellyCenter, radius: w * 0.12)),
    );
    final tri = Path()
      ..moveTo(cx - w * 0.038, h * 0.76 - w * 0.052)
      ..lineTo(cx - w * 0.038, h * 0.76 + w * 0.052)
      ..lineTo(cx + w * 0.055, h * 0.76)
      ..close();
    canvas.drawPath(tri, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(_MochiPainter old) => old.sleepy != sleepy;
}

/// Empty-state block with mascot + message.
class MochiEmpty extends StatelessWidget {
  const MochiEmpty({super.key, required this.message, this.action});
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MochiMascot(size: 120, sleepy: true),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: 0.65),
              ),
            ),
            if (action != null) ...[const SizedBox(height: 20), action!],
          ],
        ),
      ),
    );
  }
}
