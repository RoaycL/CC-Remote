import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';

import '../theme.dart';

/// Hit target of a main-window top-bar tool button, measured from UU 4.50:
/// macOS 36×24 pills spaced 8 apart inside a 36-high capsule; Windows 48×48
/// title-bar buttons.
class MdToolTarget extends StatelessWidget {
  const MdToolTarget({super.key, required this.hover, required this.child});

  final bool hover;
  final Widget child;

  static bool get _windows => defaultTargetPlatform == TargetPlatform.windows;

  /// Gap between neighbouring tool buttons.
  static double get gap => _windows ? 0 : 8;

  @override
  Widget build(BuildContext context) {
    final pill = AnimatedContainer(
      duration: const Duration(milliseconds: 100),
      width: 36,
      height: _windows ? 32 : 24,
      decoration: BoxDecoration(
        color: hover ? MdColors.sidebarSelected : Colors.transparent,
        borderRadius: BorderRadius.circular(_windows ? 6 : 12),
      ),
      alignment: Alignment.center,
      child: child,
    );
    if (!_windows) return pill;
    return SizedBox(width: 48, height: 48, child: Center(child: pill));
  }
}
