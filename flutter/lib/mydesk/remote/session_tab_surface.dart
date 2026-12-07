import 'package:flutter/material.dart';

/// Paints the curved tab shoulders without moving its contents below the
/// common center line of the title bar.
class MdSessionTabSurface extends StatelessWidget {
  const MdSessionTabSurface({
    super.key,
    required this.color,
    required this.child,
  });

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
        painter: _SessionTabPainter(color),
        child: child,
      );
}

class _SessionTabPainter extends CustomPainter {
  const _SessionTabPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 36 || size.height < 20) return;
    final top = size.height > 32 ? size.height - 32 : 0.0;
    final w = size.width;
    final h = size.height;
    // Convex top corners and outward-curving feet, flush to the canvas.
    final shape = Path()
      ..moveTo(0, h)
      ..cubicTo(5, h, 9, h - 4, 9, h - 10)
      ..lineTo(9, top + 9)
      ..quadraticBezierTo(9, top, 18, top)
      ..lineTo(w - 18, top)
      ..quadraticBezierTo(w - 9, top, w - 9, top + 9)
      ..lineTo(w - 9, h - 10)
      ..cubicTo(w - 9, h - 4, w - 5, h, w, h)
      ..close();
    canvas.drawPath(shape, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_SessionTabPainter oldDelegate) =>
      color != oldDelegate.color;
}
