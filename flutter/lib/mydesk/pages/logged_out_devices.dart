import 'package:flutter/material.dart';

import '../theme.dart';
import '../widgets/account_popover.dart';

class MdLoggedOutDevices extends StatelessWidget {
  const MdLoggedOutDevices({super.key});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFFF6F9FC),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(36, 22, 36, 0),
            child: Text('全部设备', style: MdText.big),
          ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 390,
                      child: AspectRatio(
                        aspectRatio: 390 / 228,
                        child: CustomPaint(painter: _DeviceIllustration()),
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      '用 MyDesk 把电脑和手机集中在同一个设备列表中。',
                      textAlign: TextAlign.center,
                      style:
                          TextStyle(fontSize: 15, color: MdColors.textPrimary),
                    ),
                    const SizedBox(height: 16),
                    const MdLoginButton(onPressed: openMdLogin),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DeviceIllustration extends CustomPainter {
  const _DeviceIllustration();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 390, size.height / 228);
    final paint = Paint();
    void rect(
        double x, double y, double w, double h, double radius, Color color) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, w, h), Radius.circular(radius)),
        paint..color = color,
      );
    }

    void dot(double x, double y, double radius, Color color) {
      canvas.drawCircle(Offset(x, y), radius, paint..color = color);
    }

    const frame = Color(0xFF27334C);
    const mist = Color(0xFFE7EFFF);
    const lines = Color(0xFFBAC9E2);
    const screen = Color(0xFFF7FAFF);

    canvas.drawOval(const Rect.fromLTWH(30, 7, 330, 200),
        paint..color = const Color(0xFFEFF5FF));
    canvas.drawOval(const Rect.fromLTWH(8, 199, 374, 22),
        paint..color = const Color(0xFFE7EFFA));
    dot(27, 85, 6, const Color(0xFF8AB9FD));
    dot(359, 67, 5, const Color(0xFF70D6BC));
    dot(291, 16, 4, const Color(0xFF8AB9FD));

    rect(47, 26, 248, 166, 12, frame);
    rect(54, 33, 234, 152, 6, screen);
    rect(54, 33, 59, 152, 6, mist);
    rect(64, 47, 15, 15, 4, MdColors.accent);
    rect(64, 78, 38, 5, 2.5, lines);
    rect(64, 93, 28, 5, 2.5, lines);
    rect(64, 108, 33, 5, 2.5, lines);
    rect(125, 50, 64, 7, 3.5, frame);
    for (var i = 0; i < 3; i++) {
      final y = 68.0 + i * 34;
      rect(125, y, 148, 28, 6, Colors.white);
      rect(133, y + 5, 18, 18, 5, mist);
      rect(137, y + 9, 10, 7, 2, MdColors.accentLight);
      rect(158, y + 8, 50 - i * 6, 4, 2, lines);
      rect(158, y + 16, 29, 3, 1.5, mist);
      dot(262, y + 14, 3, i == 1 ? lines : MdColors.online);
    }
    rect(29, 187, 284, 14, 6, const Color(0xFF8498BD));
    rect(141, 187, 62, 5, 3, const Color(0xFF526687));

    rect(260, 70, 86, 143, 14, frame);
    rect(265, 75, 76, 133, 10, screen);
    rect(293, 80, 20, 3, 2, frame);
    rect(273, 92, 33, 5, 2, frame);
    for (var i = 0; i < 3; i++) {
      final y = 105.0 + i * 27;
      rect(272, y, 62, 22, 5, mist);
      rect(277, y + 5, 12, 12, 3, MdColors.accentLight);
      rect(294, y + 7, 24, 3, 1.5, lines);
      rect(294, y + 13, 17, 2, 1, lines);
      dot(327, y + 11, 2, i == 1 ? lines : MdColors.online);
    }
    rect(291, 201, 24, 2, 1, frame);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DeviceIllustration oldDelegate) => false;
}
