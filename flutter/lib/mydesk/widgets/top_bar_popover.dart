import 'package:flutter/material.dart';

import '../theme.dart';
import 'glass.dart';

class MdToolButton extends StatelessWidget {
  const MdToolButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color = MdColors.textSecondary,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        minimumSize: const Size(38, 32),
        maximumSize: const Size(38, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
        foregroundColor: color,
      ),
      icon: Icon(icon, size: 18),
    );
  }
}

class MdTopBarPopover extends StatelessWidget {
  const MdTopBarPopover({
    super.key,
    required this.glass,
    required this.icon,
    required this.tooltip,
    required this.builder,
    this.iconColor = MdColors.textSecondary,
  });

  final bool glass;
  final IconData icon;
  final String tooltip;
  final Color iconColor;
  final Widget Function(BuildContext context, VoidCallback close) builder;

  void _show(BuildContext context) {
    final overlay = Navigator.of(context, rootNavigator: true)
        .overlay!
        .context
        .findRenderObject()! as RenderBox;
    final anchor = context.findRenderObject()! as RenderBox;
    Offset anchorCenter() => anchor.localToGlobal(
          anchor.size.bottomCenter(Offset.zero),
          ancestor: overlay,
        );
    final initialCenter = anchorCenter();

    showGeneralDialog<void>(
      context: context,
      barrierColor: Colors.transparent,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: Duration.zero,
      pageBuilder: (context, _, __) {
        final close = Navigator.of(context).pop<void>;
        return LayoutBuilder(builder: (context, constraints) {
          const margin = 8.0;
          final center = anchor.attached ? anchorCenter() : initialCenter;
          final width = (constraints.maxWidth - margin * 2).clamp(0.0, 240.0);
          final left = (center.dx - width / 2)
              .clamp(margin, constraints.maxWidth - width - margin);
          final top = center.dy + (glass ? 9 : 5);
          final child = ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: (constraints.maxHeight - top - margin)
                  .clamp(0.0, double.infinity),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: SingleChildScrollView(child: builder(context, close)),
            ),
          );
          return Stack(
            children: [
              Positioned(
                top: top,
                left: left,
                width: width,
                child: glass
                    ? Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned(
                            left:
                                (center.dx - left - 7).clamp(18.0, width - 32),
                            top: -7,
                            child: const CustomPaint(
                              size: Size(14, 8),
                              painter: _GlassNotch(),
                            ),
                          ),
                          MdGlass(radius: 20, child: child),
                        ],
                      )
                    : DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: MdColors.cardBorder),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x260D2348),
                              blurRadius: 22,
                              offset: Offset(0, 7),
                            ),
                          ],
                        ),
                        child: child,
                      ),
              ),
            ],
          );
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) => MdToolButton(
        icon: icon,
        color: iconColor,
        tooltip: tooltip,
        onPressed: () => _show(context),
      );
}

class _GlassNotch extends CustomPainter {
  const _GlassNotch();

  @override
  void paint(Canvas canvas, Size size) {
    final edge = Path()
      ..moveTo(0, size.height)
      ..lineTo(size.width / 2 - 2, 1.5)
      ..quadraticBezierTo(size.width / 2, -0.5, size.width / 2 + 2, 1.5)
      ..lineTo(size.width, size.height);
    canvas.drawPath(edge, Paint()..color = const Color(0xB3FFFFFF));
    canvas.drawPath(
      edge,
      Paint()
        ..color = const Color(0xEDFFFFFF)
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_GlassNotch oldDelegate) => false;
}

class MdPopoverRow extends StatelessWidget {
  const MdPopoverRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    required this.glass,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool glass;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(8);
    return Ink(
      decoration: BoxDecoration(
        color: glass ? const Color(0x66FFFFFF) : MdColors.sidebarBg,
        borderRadius: radius,
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            children: [
              Icon(icon, size: 16, color: MdColors.textSecondary),
              const SizedBox(width: 8),
              Expanded(child: Text(label, style: MdText.body)),
              const Icon(Icons.chevron_right,
                  size: 14, color: MdColors.textMuted),
            ],
          ),
        ),
      ),
    );
  }
}
