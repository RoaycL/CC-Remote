// UU 悬浮球: in fullscreen the control center is a 44×44 ball that can be
// dragged anywhere. Dropped near an edge it docks and collapses into an
// 18×44 (left/right) or 44×18 (top/bottom) tab; dragging it off the edge
// brings the round ball back. ⌃⌥O (macOS) / Ctrl+Alt+G (Windows) hides it.
import 'package:flutter/material.dart';

import '../widgets/open_icon.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show isMacOS;

import '../theme.dart';
import 'session_state.dart';

enum MdBallDock { none, left, right, top, bottom }

const double kMdBallSize = 44;
const double _kTab = 18;
const double _kSnap = 28;

String get mdFloatingBallShortcut => isMacOS ? '⌃⌥O' : 'Ctrl+Alt+G';

/// The ball's look for a dock state; [onTap] opens the control center.
class MdFloatingBall extends StatefulWidget {
  const MdFloatingBall({
    super.key,
    required this.dock,
    required this.onTap,
    required this.tooltip,
    this.focusNode,
    this.open = false,
  });

  final MdBallDock dock;
  final VoidCallback? onTap;
  final String tooltip;
  final FocusNode? focusNode;
  final bool open;

  @override
  State<MdFloatingBall> createState() => _MdFloatingBallState();
}

class _MdFloatingBallState extends State<MdFloatingBall> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final dock = widget.dock;
    final vertical = dock == MdBallDock.left || dock == MdBallDock.right;
    final collapsed = dock != MdBallDock.none;
    final size = !collapsed
        ? const Size.square(kMdBallSize)
        : vertical
            ? const Size(_kTab, kMdBallSize)
            : const Size(kMdBallSize, _kTab);
    final pressed = _down || widget.open;
    final dark = MdColors.isMacDark(context);
    final accent = dark ? MdColors.darkAccentText : MdColors.accent;
    final bg = dark
        ? (pressed || _hover ? MdColors.darkControlHover : MdColors.darkControl)
        : pressed
            ? const Color(0xFFDCE6FA)
            : _hover
                ? Colors.white
                : const Color(0xEBF7F8FA);
    const r = Radius.circular(9);
    final shape = !collapsed
        ? const BoxDecoration(shape: BoxShape.circle)
        : BoxDecoration(
            borderRadius: switch (dock) {
              MdBallDock.left =>
                const BorderRadius.only(topRight: r, bottomRight: r),
              MdBallDock.right =>
                const BorderRadius.only(topLeft: r, bottomLeft: r),
              MdBallDock.top =>
                const BorderRadius.only(bottomLeft: r, bottomRight: r),
              _ => const BorderRadius.only(topLeft: r, topRight: r),
            },
          );
    final icon = !collapsed
        ? MdOpenIcon(Icons.tune_rounded,
            size: 20,
            color: pressed
                ? accent
                : MdColors.adaptive(
                    context, const Color(0xff232933), MdColors.darkText))
        : MdOpenIcon(
            switch (dock) {
              MdBallDock.left => Icons.chevron_right_rounded,
              MdBallDock.right => Icons.chevron_left_rounded,
              MdBallDock.top => Icons.expand_more_rounded,
              _ => Icons.expand_less_rounded,
            },
            size: 16,
            color: _hover || pressed
                ? accent
                : MdColors.adaptive(
                    context, const Color(0xff5c6370), MdColors.darkSecondary));
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Focus(
          focusNode: widget.focusNode,
          child: GestureDetector(
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: size.width,
              height: size.height,
              alignment: Alignment.center,
              decoration: shape.copyWith(
                color: bg,
                border: Border.all(
                    color:
                        dark ? MdColors.darkBorder : const Color(0x1F000000)),
                boxShadow: const [
                  BoxShadow(
                      color: Color(0x29000000),
                      blurRadius: 8,
                      offset: Offset(0, 2)),
                ],
              ),
              child: icon,
            ),
          ),
        ),
      ),
    );
  }
}

/// Fills the session area and places the ball; only the ball takes input.
class MdFloatingBallHost extends StatefulWidget {
  const MdFloatingBallHost({super.key, required this.builder});

  final Widget Function(MdBallDock dock) builder;

  @override
  State<MdFloatingBallHost> createState() => _MdFloatingBallHostState();
}

class _MdFloatingBallHostState extends State<MdFloatingBallHost> {
  // Shared by every session window of this process, like UU.
  static MdBallDock _dock = MdBallDock.top;
  static double _along = 0.82; // position along the docked edge (0..1)
  static Offset? _free; // top-left when not docked
  Offset? _drag;

  Size _sizeFor(MdBallDock dock) => switch (dock) {
        MdBallDock.none => const Size.square(kMdBallSize),
        MdBallDock.left || MdBallDock.right => const Size(_kTab, kMdBallSize),
        _ => const Size(kMdBallSize, _kTab),
      };

  Offset _topLeft(Size area) {
    if (_drag != null) return _drag!;
    final s = _sizeFor(_dock);
    double along(double extent, double own) =>
        ((extent - own) * _along).clamp(0, (extent - own).clamp(0, 1e9));
    return switch (_dock) {
      MdBallDock.none => _free ?? Offset(area.width - 60, 8),
      MdBallDock.left => Offset(0, along(area.height, s.height)),
      MdBallDock.right =>
        Offset(area.width - s.width, along(area.height, s.height)),
      MdBallDock.top => Offset(along(area.width, s.width), 0),
      MdBallDock.bottom =>
        Offset(along(area.width, s.width), area.height - s.height),
    };
  }

  void _end(Size area) {
    final p = _drag;
    if (p == null) return;
    final c = p + const Offset(kMdBallSize / 2, kMdBallSize / 2);
    final gaps = {
      MdBallDock.left: p.dx,
      MdBallDock.right: area.width - p.dx - kMdBallSize,
      MdBallDock.top: p.dy,
      MdBallDock.bottom: area.height - p.dy - kMdBallSize,
    };
    final nearest = gaps.entries.reduce((a, b) => a.value <= b.value ? a : b);
    setState(() {
      if (nearest.value <= _kSnap) {
        _dock = nearest.key;
        final horizontal =
            _dock == MdBallDock.top || _dock == MdBallDock.bottom;
        _along = horizontal
            ? (c.dx / area.width).clamp(0.0, 1.0)
            : (c.dy / area.height).clamp(0.0, 1.0);
        _free = null;
      } else {
        _dock = MdBallDock.none;
        _free = p;
      }
      _drag = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final area = box.biggest;
      final pos = _topLeft(area);
      final dock = _drag != null ? MdBallDock.none : _dock;
      return Stack(children: [
        Positioned(
          left: pos.dx,
          top: pos.dy,
          child: GestureDetector(
            behavior: HitTestBehavior.deferToChild,
            onPanStart: (d) => setState(() {
              // Undock into a full ball centred under the pointer.
              final local = d.localPosition;
              _drag = Offset(
                (pos.dx + local.dx - kMdBallSize / 2)
                    .clamp(0, area.width - kMdBallSize),
                (pos.dy + local.dy - kMdBallSize / 2)
                    .clamp(0, area.height - kMdBallSize),
              );
            }),
            onPanUpdate: (d) => setState(() {
              final p = (_drag ?? pos) + d.delta;
              _drag = Offset(p.dx.clamp(0, area.width - kMdBallSize),
                  p.dy.clamp(0, area.height - kMdBallSize));
            }),
            onPanEnd: (_) => _end(area),
            onPanCancel: () => _end(area),
            child: widget.builder(dock),
          ),
        ),
      ]);
    });
  }
}

/// ⌃⌥O / Ctrl+Alt+G toggles 全屏状态隐藏悬浮球 while a session window is open.
class MdFloatingBallShortcut extends StatefulWidget {
  const MdFloatingBallShortcut({super.key, required this.child});

  final Widget child;

  @override
  State<MdFloatingBallShortcut> createState() => _MdFloatingBallShortcutState();
}

class _MdFloatingBallShortcutState extends State<MdFloatingBallShortcut> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final keys = HardwareKeyboard.instance;
    final key = isMacOS ? LogicalKeyboardKey.keyO : LogicalKeyboardKey.keyG;
    final physical =
        isMacOS ? PhysicalKeyboardKey.keyO : PhysicalKeyboardKey.keyG;
    if ((event.logicalKey != key && event.physicalKey != physical) ||
        !keys.isControlPressed ||
        !keys.isAltPressed ||
        keys.isShiftPressed ||
        keys.isMetaPressed) {
      return false;
    }
    setMyDeskHideFloatingBall(!myDeskHideFloatingBall.value);
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
