// Anchored popovers for the top-right tool cluster.
//
// macOS: frosted "liquid glass" surface (blurred backdrop, translucent white
// fill, bright hairline edge, soft wide shadow), like the system menus on
// macOS 26. Windows/Linux: flat white card with a thin border.
import 'dart:io' show Platform;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme.dart';
import '../i18n/i18n.dart';

bool get mdGlassPlatform => Platform.isMacOS;

/// Frosted surface. On non-macOS platforms it degrades to a flat card.
class MdGlass extends StatelessWidget {
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final bool glass;
  // Flat-card outline; defaults to the shared card border.
  final Color? borderColor;

  const MdGlass({
    super.key,
    required this.child,
    this.radius = 14,
    this.padding = EdgeInsets.zero,
    this.borderColor,
    bool? glass,
  }) : glass = glass ?? false;

  @override
  Widget build(BuildContext context) {
    final r = BorderRadius.circular(radius);
    final dark = MdColors.isMacDark(context);
    final surface = dark ? MdColors.darkRaised : Colors.white;
    if (!glass) {
      return Container(
        padding: padding,
        decoration: BoxDecoration(
          color: surface,
          borderRadius: r,
          border: Border.all(
              color: borderColor ??
                  (dark ? MdColors.darkBorder : MdColors.cardBorder)),
          boxShadow: const [
            BoxShadow(
                color: Color(0x1F000000), blurRadius: 24, offset: Offset(0, 8)),
          ],
        ),
        child: child,
      );
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: r,
        boxShadow: const [
          BoxShadow(
              color: Color(0x22000000), blurRadius: 34, offset: Offset(0, 12)),
          BoxShadow(
              color: Color(0x0F000000), blurRadius: 4, offset: Offset(0, 1)),
        ],
      ),
      child: ClipRRect(
        borderRadius: r,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              borderRadius: r,
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  surface.mdAlpha(0.80),
                  surface.mdAlpha(0.66),
                ],
              ),
              border: Border.all(
                  color:
                      dark ? MdColors.darkOutline : Colors.white.mdAlpha(0.75),
                  width: 1),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Shows [builder]'s content below [anchor], right-aligned to it (or
/// left-aligned with [alignLeft]). Closes on outside click or Esc. Returns
/// the value passed to Navigator.pop.
Future<T?> showMdPopover<T>({
  required BuildContext anchor,
  required WidgetBuilder builder,
  double width = 200,
  double gap = 8,
  bool alignLeft = false,
}) {
  final box = anchor.findRenderObject() as RenderBox;
  final overlay =
      Navigator.of(anchor).overlay!.context.findRenderObject() as RenderBox;
  final rect = Rect.fromPoints(
    box.localToGlobal(Offset.zero, ancestor: overlay),
    box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
  );
  return Navigator.of(anchor).push(_MdPopoverRoute<T>(
    anchorRect: rect,
    width: width,
    gap: gap,
    alignLeft: alignLeft,
    builder: builder,
  ));
}

class _MdPopoverRoute<T> extends PopupRoute<T> {
  final Rect anchorRect;
  final double width;
  final double gap;
  final bool alignLeft;
  final WidgetBuilder builder;

  _MdPopoverRoute({
    required this.anchorRect,
    required this.width,
    required this.gap,
    required this.alignLeft,
    required this.builder,
  });

  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;
  @override
  String? get barrierLabel => tr('关闭');
  @override
  Duration get transitionDuration => const Duration(milliseconds: 140);
  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 90);

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation) {
    final screen = MediaQuery.of(context).size;
    final right = (screen.width - anchorRect.right).clamp(8.0, screen.width);
    final left =
        anchorRect.left.clamp(8.0, (screen.width - width - 8).clamp(8.0, 1e9));
    return Stack(children: [
      Positioned(
        top: anchorRect.bottom + gap,
        left: alignLeft ? left : null,
        right: alignLeft ? null : right,
        width: width,
        child:
            Material(type: MaterialType.transparency, child: builder(context)),
      ),
    ]);
  }

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation, Widget child) {
    final curved =
        CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
    return FadeTransition(
      opacity: curved,
      child: ScaleTransition(
        alignment: alignLeft ? Alignment.topLeft : Alignment.topRight,
        scale: Tween(begin: 0.96, end: 1.0).animate(curved),
        child: child,
      ),
    );
  }
}

/// One row of a popover menu. Hover = soft grey (never a dark fill).
class MdMenuItem extends StatefulWidget {
  final IconData? icon;
  final String label;
  final VoidCallback? onTap;
  final Color? color;
  final Widget? trailing;
  // Overrides for menus that copy a specific UU control (e.g. a combo box).
  final double? height;
  final double? radius;
  final double? fontSize;

  const MdMenuItem({
    super.key,
    this.icon,
    required this.label,
    this.onTap,
    this.color,
    this.trailing,
    this.height,
    this.radius,
    this.fontSize,
  });

  @override
  State<MdMenuItem> createState() => _MdMenuItemState();
}

class _MdMenuItemState extends State<MdMenuItem> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final glass = mdGlassPlatform;
    final enabled = widget.onTap != null;
    final fg = !enabled
        ? MdColors.adaptive(
            context, MdColors.actionDisabled, MdColors.darkDisabled)
        : (widget.color ?? MdColors.primaryText(context));
    final bg = !enabled
        ? Colors.transparent
        : _down
            ? MdColors.adaptive(context,
                Colors.black.mdAlpha(glass ? 0.09 : 0.07), MdColors.darkOutline)
            : _hover
                ? MdColors.adaptive(
                    context,
                    Colors.black.mdAlpha(glass ? 0.06 : 0.045),
                    MdColors.darkBorder)
                : Colors.transparent;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          // UU's Mac menu items are 24 pt (native menu metrics).
          height: widget.height ?? (glass ? 24 : 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius:
                BorderRadius.circular(widget.radius ?? (glass ? 8 : 6)),
          ),
          child: Row(
            children: [
              if (widget.icon != null) ...[
                Icon(widget.icon, size: glass ? 14 : 16, color: fg),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  widget.label,
                  style: TextStyle(
                      fontSize: widget.fontSize ?? 13, color: fg, height: 1.2),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (widget.trailing != null) widget.trailing!,
            ],
          ),
        ),
      ),
    );
  }
}

class MdMenuDivider extends StatelessWidget {
  const MdMenuDivider({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 10),
        child: Container(
          height: 1,
          color: MdColors.adaptive(
              context,
              Colors.black.mdAlpha(mdGlassPlatform ? 0.08 : 0.06),
              MdColors.darkBorder),
        ),
      );
}

/// Menu-shaped popover body.
class MdMenuSurface extends StatelessWidget {
  final List<Widget> children;
  final double? radius;
  final double? padding;
  const MdMenuSurface(
      {super.key, required this.children, this.radius, this.padding});

  @override
  Widget build(BuildContext context) => MdGlass(
        glass: mdGlassPlatform,
        radius: radius ?? (mdGlassPlatform ? 14 : 8),
        padding: EdgeInsets.all(padding ?? 5),
        child: Column(mainAxisSize: MainAxisSize.min, children: children),
      );
}
