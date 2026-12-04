import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'incoming_banner.dart';

/// Title-bar drag area for the main window.
///
/// The native drag (`performDrag`) follows the physical mouse, so it does not
/// react to pointer events injected by a remote controller: someone
/// controlling this Mac could move every window except ours. While this
/// device is being controlled we move the window ourselves from the pointer
/// stream instead; otherwise the native drag is kept for local use.
class MdDragArea extends StatefulWidget {
  const MdDragArea({super.key, required this.child});

  final Widget child;

  @override
  State<MdDragArea> createState() => _MdDragAreaState();
}

class _MdDragAreaState extends State<MdDragArea> {
  bool _manual = false;
  Offset? _grab; // pointer position inside the window when the drag began
  Offset? _window; // last window position we asked for
  Offset? _pending; // newest pointer position not yet applied
  bool _moving = false;

  Future<void> _start(DragStartDetails d) async {
    _manual = MdIncomingState.instance.count > 0;
    if (!_manual) {
      windowManager.startDragging();
      return;
    }
    _grab = d.globalPosition;
    _window = null;
    _pending = null;
    _window = await windowManager.getPosition();
    _flush();
  }

  void _update(DragUpdateDetails d) {
    if (!_manual) return;
    _pending = d.globalPosition;
    _flush();
  }

  // One move at a time. The window offset is anchored to the grab point, so
  // a pointer event measured before the previous move landed only causes a
  // small overshoot that the next event corrects; errors never accumulate.
  Future<void> _flush() async {
    if (_moving || _window == null || _grab == null) return;
    while (_pending != null) {
      final p = _pending!;
      _pending = null;
      final next = _window! + (p - _grab!);
      if (next == _window) continue;
      _moving = true;
      _window = next;
      try {
        await windowManager.setPosition(next);
      } finally {
        _moving = false;
      }
    }
  }

  void _end() {
    _manual = false;
    _grab = null;
    _window = null;
    _pending = null;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: _start,
      onPanUpdate: _update,
      onPanEnd: (_) => _end(),
      onPanCancel: _end,
      child: widget.child,
    );
  }
}
