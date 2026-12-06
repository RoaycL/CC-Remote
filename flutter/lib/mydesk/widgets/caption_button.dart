// Windows-native window caption buttons (minimize / maximize / restore /
// close): Segoe Fluent Icons glyphs (Segoe MDL2 Assets on Windows 10) at the
// system size and hover/pressed colours, instead of RustDesk's drawn icons.
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../i18n/i18n.dart';
import '../theme.dart';

enum MdCaption { minimize, maximize, restore, close }

extension on MdCaption {
  String get glyph => switch (this) {
        MdCaption.minimize => '',
        MdCaption.maximize => '',
        MdCaption.restore => '',
        MdCaption.close => '',
      };
}

const kMdCaptionWidth = 46.0;
const _kCloseHover = Color(0xFFC42B1C);
const _kClosePressed = Color(0xFFC83C31);

class MdCaptionButton extends StatefulWidget {
  const MdCaptionButton({
    super.key,
    required this.kind,
    this.onTap,
    this.height = 32,
    this.width = kMdCaptionWidth,
    this.onDark = false,
    this.tooltip,
  });

  final MdCaption kind;
  final VoidCallback? onTap;
  final double height;
  final double width;

  /// White glyph for coloured / dark title bars (e.g. the setup banner).
  final bool onDark;
  final String? tooltip;

  @override
  State<MdCaptionButton> createState() => _MdCaptionButtonState();
}

class _MdCaptionButtonState extends State<MdCaptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final close = widget.kind == MdCaption.close;
    final base = widget.onDark ? Colors.white : const Color(0xFF1B1B1B);
    Color bg = Colors.transparent;
    Color fg = base.mdAlpha(enabled ? (widget.onDark ? 1 : 0.9) : 0.36);
    if (enabled && (_hover || _down)) {
      if (close) {
        bg = _down ? _kClosePressed : _kCloseHover;
        fg = Colors.white;
      } else {
        bg = base.mdAlpha(_down ? 0.10 : 0.06);
        if (widget.onDark) bg = Colors.white.mdAlpha(_down ? 0.24 : 0.16);
      }
    }
    Widget button = MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _down = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          width: widget.width,
          height: widget.height,
          color: bg,
          alignment: Alignment.center,
          child: Text(
            widget.kind.glyph,
            style: TextStyle(
              fontFamily: 'Segoe Fluent Icons',
              fontFamilyFallback: const ['Segoe MDL2 Assets'],
              fontSize: 10,
              height: 1,
              color: fg,
            ),
          ),
        ),
      ),
    );
    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      button = Tooltip(
        message: widget.tooltip!,
        waitDuration: const Duration(milliseconds: 800),
        child: button,
      );
    }
    return button;
  }
}

/// Minimize / maximize-restore / close for the frameless main window on
/// Windows and Linux. macOS keeps its traffic lights.
class MdWindowCaptions extends StatefulWidget {
  const MdWindowCaptions({super.key});

  static bool get shown => !Platform.isMacOS;
  // UU's main window title bar buttons are 48×48 on Windows.
  static double get buttonSize => Platform.isWindows ? 48 : kMdCaptionWidth;
  static double get height => Platform.isWindows ? 48 : 32;
  // UU's Windows main window has only minimize and close.
  static bool get _maximizable => !Platform.isWindows;
  static double get width => buttonSize * (_maximizable ? 3 : 2);

  @override
  State<MdWindowCaptions> createState() => _MdWindowCaptionsState();
}

class _MdWindowCaptionsState extends State<MdWindowCaptions>
    with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    windowManager.isMaximized().then((v) {
      if (mounted) setState(() => _maximized = v);
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);
  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  Future<void> _toggle() async {
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      MdCaptionButton(
          kind: MdCaption.minimize,
          height: MdWindowCaptions.height,
          width: MdWindowCaptions.buttonSize,
          tooltip: tr('最小化'),
          onTap: () => windowManager.minimize()),
      if (MdWindowCaptions._maximizable)
        MdCaptionButton(
            kind: _maximized ? MdCaption.restore : MdCaption.maximize,
            height: MdWindowCaptions.height,
            width: MdWindowCaptions.buttonSize,
            tooltip: _maximized ? tr('向下还原') : tr('最大化'),
            onTap: _toggle),
      MdCaptionButton(
          kind: MdCaption.close,
          height: MdWindowCaptions.height,
          width: MdWindowCaptions.buttonSize,
          tooltip: tr('关闭'),
          onTap: () => windowManager.close()),
    ]);
  }
}
