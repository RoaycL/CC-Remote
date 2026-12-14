import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../widgets/open_icon.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/scale.dart';

import 'auto_unlock.dart';
import 'auto_unlock_ui.dart';
import 'floating_ball.dart';
import 'microphone.dart';
import 'session_state.dart';
import '../i18n/i18n.dart';
import '../theme.dart';
import '../native/md_native.dart';

// Windows: UU 4.50 Windows QMenu QSS (GameViewer.exe, see docs/T159):
// #FAFFFFFF panel, 1 px black 6% border, 7 px corners, 2 px vertical
// padding; items 26 px high with a 3/5 px margin, 3 px corners, black 5%
// hover, 14 px text; 6x12 arrow; 1 px #EFEFEF separators between groups.
// Icons are drawn about the size of the text (16 px), with a wider gap.
//
// macOS: UU Mac builds this menu as a native NSMenu (FloatingBallMenuViewModel
// + NSMenuDelegate, ✓ marks, "fnF" style shortcuts) in the light Aqua
// appearance. Metrics measured from a native NSMenu on this macOS: 13 pt menu
// font in labelColor (black 85%), 24 px rows, a #3478F6 highlight with white
// text inset 6 px with 6 px corners, ✓ 8 px and text 25 px into the
// highlight, 11 px separator rows with a black 10% line from the text column
// to 17 px before the edge, 6x9 chevron and shortcuts in black 50%, 12 px
// panel corners. Both platforms use the same item artwork.
final bool _mac = isMacOS;
final double _menuIcon = 16;
final Color _menuText =
    _mac ? const Color(0xd9000000) : const Color(0xff040b18);
final Color _menuHint =
    _mac ? const Color(0x80000000) : const Color(0xff4d504f);
final Color _menuSubtle =
    _mac ? const Color(0x80000000) : const Color(0xff606266);
final Color _menuArrow =
    _mac ? const Color(0x80000000) : const Color(0xff6b6b6b);
final Color _menuExit =
    _mac ? const Color(0xffff3b30) : const Color(0xffc94032);
const _macHighlight = Color(0xff3478f6);

final _menuStyle = MenuStyle(
  backgroundColor: WidgetStatePropertyAll(
      _mac ? const Color(0xf5f6f6f6) : const Color(0xfaffffff)),
  surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
  shadowColor: WidgetStatePropertyAll(
      _mac ? const Color(0x59000000) : const Color(0x33000000)),
  elevation: WidgetStatePropertyAll(_mac ? 10 : 6),
  padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: _mac ? 4 : 2)),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(
      side: BorderSide(
          color: _mac ? const Color(0x1f000000) : const Color(0x0f000000),
          width: _mac ? 0.5 : 1),
      borderRadius: BorderRadius.all(Radius.circular(_mac ? 12 : 7)),
    ),
  ),
);

MenuStyle _menuStyleFor(bool dark) => dark
    ? _menuStyle.copyWith(
        backgroundColor: const WidgetStatePropertyAll(MdColors.darkRaised),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
          side: const BorderSide(color: MdColors.darkOutline, width: 0.5),
          borderRadius: BorderRadius.circular(12),
        )),
      )
    : _menuStyle;

bool _active(Set<WidgetState> states) =>
    states.contains(WidgetState.hovered) ||
    states.contains(WidgetState.focused) ||
    states.contains(WidgetState.pressed);

final _itemStyle = ButtonStyle(
  foregroundColor: WidgetStateProperty.resolveWith(
    (states) => states.contains(WidgetState.disabled)
        ? (_mac ? const Color(0x42000000) : const Color(0xffa8abb2))
        : (_mac && _active(states) ? Colors.white : _menuText),
  ),
  backgroundColor: WidgetStateProperty.resolveWith(
    (states) => !states.contains(WidgetState.disabled) && _active(states)
        ? (_mac ? _macHighlight : const Color(0x0d000000))
        : Colors.transparent,
  ),
  overlayColor: const WidgetStatePropertyAll(Colors.transparent),
  minimumSize:
      WidgetStatePropertyAll(_mac ? const Size(0, 24) : const Size(262, 26)),
  padding: WidgetStatePropertyAll(_mac
      ? const EdgeInsets.only(left: 8, right: 14)
      : const EdgeInsets.only(left: 9, right: 9)),
  shape: WidgetStatePropertyAll(RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(_mac ? 6 : 3)))),
  textStyle: WidgetStatePropertyAll(TextStyle(fontSize: _mac ? 13 : 14)),
);

ButtonStyle _itemStyleFor(bool dark) => dark
    ? _itemStyle.copyWith(
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return MdColors.darkDisabled;
          }
          return _active(states) ? Colors.white : MdColors.darkText;
        }),
      )
    : _itemStyle;

/// The menu is built as a node tree: macOS hands it to a native NSMenu (as
/// UU Mac does), Windows renders it with the UU Windows metrics below.
sealed class _Node {
  const _Node();
}

class _Item extends _Node {
  const _Item(this.label,
      {this.onPressed,
      this.icon,
      this.checked,
      this.color,
      this.hint,
      this.subtitle});
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool? checked;
  final Color? color;
  final String? hint;
  final String? subtitle;
}

class _Sub extends _Node {
  const _Sub(this.label, this.icon, this.children);
  final String label;
  final IconData icon;
  final List<_Node> children;
}

class _Header extends _Node {
  const _Header(this.label);
  final String label;
}

class _Sep extends _Node {
  const _Sep();
}

const _sep = _Sep();

/// Separator: Windows 1 px full-width #EFEFEF; macOS an 11 px row with a
/// 1 px black 10% line from the text column (31 px) to 17 px from the edge.
/// The menu panel lays children out start-aligned, so the line must ask for
/// the full width or it collapses to nothing.
final Widget _sepWidget = _mac
    ? const Padding(
        padding: EdgeInsets.fromLTRB(31, 5, 17, 5),
        child: SizedBox(
            width: double.infinity,
            height: 1,
            child: ColoredBox(color: Color(0x1a000000))),
      )
    : const SizedBox(
        width: double.infinity,
        height: 1,
        child: ColoredBox(color: Color(0xffefefef)),
      );

/// Windows: QMenu::item margin 3/5 px around the 26 px hover band.
/// macOS: the 24 px highlight is inset 6 px from the panel sides.
Widget _row(Widget child) => Padding(
    padding: _mac
        ? const EdgeInsets.symmetric(horizontal: 6)
        : const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
    child: child);

/// Align the icon and selection-mark columns in the fallback menu.
Widget _lead(Widget? child) => SizedBox(
      width: _menuIcon + (_mac ? 2 : 6),
      height: _menuIcon,
      child: Align(alignment: Alignment.centerLeft, child: child),
    );

/// Secondary-coloured text that turns white with the macOS highlight.
class _Hint extends StatelessWidget {
  const _Hint(this.text);
  final String text;
  @override
  Widget build(BuildContext context) {
    final fg = DefaultTextStyle.of(context).style.color;
    return Text(text,
        style: TextStyle(
            fontSize: _mac ? 13 : 14,
            color: _mac && fg == Colors.white
                ? Colors.white
                : MdColors.adaptive(
                    context, _menuHint, MdColors.darkSecondary)));
  }
}

/// Submenu arrow: UU Windows new_menu_arrow_right.svg is 6x12; the native
/// macOS chevron is 6x9.
class _Chevron extends StatelessWidget {
  const _Chevron();
  @override
  Widget build(BuildContext context) {
    final fg = DefaultTextStyle.of(context).style.color;
    return CustomPaint(
        size: _mac ? const Size(6, 9) : const Size(6, 12),
        painter: _ChevronPainter(_mac && fg == Colors.white
            ? Colors.white
            : MdColors.adaptive(context, _menuArrow, MdColors.darkSecondary)));
  }
}

class _ChevronPainter extends CustomPainter {
  const _ChevronPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      Path()
        ..moveTo(0.75, 0.75)
        ..lineTo(size.width - 0.75, size.height / 2)
        ..lineTo(0.75, size.height - 0.75),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = _mac ? 1.5 : 1.3
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_ChevronPainter old) => old.color != color;
}

String? _shortcutHint(String action) {
  final shortcut = ShortcutDisplay.formatFor(action);
  if (shortcut == null) return null;
  const keys = {'Left': '←', 'Right': '→', 'Up': '↑', 'Down': '↓'};
  final parts = shortcut.split('+');
  final key = keys[parts.last] ?? parts.last;
  final modifiers = parts.take(parts.length - 1);
  if (!isMacOS) return [...modifiers, key].join('+');
  const symbols = {'Control': '⌃', 'Option': '⌥', 'Shift': '⇧', 'Cmd': '⌘'};
  return [
    for (final modifier in symbols.keys)
      if (modifiers.contains(modifier)) symbols[modifier],
    key,
  ].join();
}

class MyDeskControlCenterButton extends StatefulWidget {
  const MyDeskControlCenterButton({
    super.key,
    required this.session,
    required this.onExit,
    this.floating = false,
    this.dock = MdBallDock.none,
  });

  final MyDeskSessionState session;
  final VoidCallback? onExit;
  final bool floating;
  final MdBallDock dock;

  @override
  State<MyDeskControlCenterButton> createState() =>
      _MyDeskControlCenterButtonState();
}

class _MyDeskControlCenterButtonState extends State<MyDeskControlCenterButton> {
  final _focusNode = FocusNode(debugLabel: 'MyDesk control center');
  final _anchorKey = GlobalKey();
  bool _nativeOpen = false;
  List<_Node> _sessionItems = const [];
  bool _loading = false;
  MdAutoUnlock? _unlock;
  VoidCallback? _detachUnlock;

  // Lock-screen prompts (对方已锁屏 / 自动解锁失败) for this session.
  void _watchAutoUnlock() {
    final ffi = widget.session.connected.value;
    final unlock = ffi?.closed == false ? ffi!.autoUnlock : null;
    if (identical(unlock, _unlock)) return;
    _detachUnlock?.call();
    _unlock = unlock;
    _detachUnlock = unlock == null
        ? null
        : MdAutoUnlockWatcher.attach(
            context,
            ffi!,
            () => myDeskDeviceName(ffi.id, ffi),
          );
  }

  @override
  void dispose() {
    _detachUnlock?.call();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _open(MenuController controller) async {
    if (_loading) return;
    final ffi = widget.session.connected.value;
    if (ffi != null && !ffi.closed) {
      setState(() => _loading = true);
      try {
        _sessionItems = await _SessionMenu(context, ffi, widget.session).load();
      } catch (error, stack) {
        debugPrint('Failed to load MyDesk session controls: $error');
        debugPrintStack(stackTrace: stack);
        _sessionItems = const [];
      }
      if (!mounted) return;
      setState(() => _loading = false);
      if (ffi.closed) return;
    } else {
      setState(() => _sessionItems = const []);
    }
    ffi?.inputModel.enterOrLeave(false);
    if (!isWindows && mdNativeMenusAvailable && await _openNative()) return;
    if (!mounted) return;
    _focusNode.requestFocus();
    controller.open();
  }

  List<_Node> _items() {
    final fullscreen = stateGlobal.fullscreen.value;
    return [
      ..._sessionItems,
      if (_sessionItems.isNotEmpty) _sep,
      _item(
        fullscreen
            ? (isMacOS ? tr('退出全屏幕') : tr('退出全屏'))
            : (isMacOS ? tr('进入全屏幕') : tr('全屏')),
        icon: fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
        hint: widget.session.connected.value == null
            ? null
            : _shortcutHint(kShortcutActionToggleFullscreen),
        onPressed: () => stateGlobal.setFullscreen(!fullscreen),
      ),
      if (!_mac) _sep,
      _item(
        tr('退出远控'),
        icon: Icons.logout,
        color: _menuExit,
        onPressed: widget.onExit,
      ),
    ];
  }

  /// macOS: pops up a real NSMenu under the button (UU Mac does the same).
  /// Returns false when the native side is unavailable, so the Flutter menu
  /// is used instead.
  Future<bool> _openNative() async {
    final box = _anchorKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return false;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final width = MediaQuery.maybeSizeOf(context)?.width ?? rect.right;
    final actions = <VoidCallback>[];
    final items = _native(_items(), actions);
    setState(() => _nativeOpen = true);
    try {
      final chosen = await mdNativeChannel.invokeMethod<int>('popUpMenu', {
        'items': items,
        'anchor': [rect.left, rect.top, rect.right, rect.bottom],
        'align':
            widget.floating && rect.center.dx < width / 2 ? 'left' : 'right',
        'gap': 3.0,
      });
      if (chosen != null && chosen >= 0 && chosen < actions.length) {
        actions[chosen]();
      }
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error) {
      debugPrint('Native control center menu failed: $error');
      return false;
    } finally {
      if (mounted) setState(() => _nativeOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    _watchAutoUnlock();
    final dark = MdColors.isMacDark(context);
    return MenuAnchor(
      childFocusNode: _focusNode,
      onClose: () => _focusNode.unfocus(
        disposition: UnfocusDisposition.previouslyFocusedChild,
      ),
      consumeOutsideTap: true,
      style: _menuStyleFor(dark).copyWith(alignment: Alignment.bottomRight),
      alignmentOffset: const Offset(0, 3),
      menuChildren: _items().map((node) => _widget(node, dark)).toList(),
      builder: (_, controller, __) =>
          KeyedSubtree(key: _anchorKey, child: _button(controller)),
    );
  }

  Widget _button(MenuController controller) {
    final open = controller.isOpen || _nativeOpen;
    final dark = MdColors.isMacDark(context);
    // Windows title bar: flat icon + label like the native/UU chrome; the
    // floating (fullscreen) and macOS variants keep the filled pill.
    final flat = isWindows && !widget.floating;
    if (widget.floating) {
      // UU fullscreen: the floating ball (docks to an edge as a tab).
      return MdFloatingBall(
        dock: widget.dock,
        focusNode: _focusNode,
        open: open,
        tooltip: tr('控制中心'),
        onTap: _loading
            ? null
            : () => controller.isOpen ? controller.close() : _open(controller),
      );
    }
    return TextButton(
      focusNode: _focusNode,
      style: TextButton.styleFrom(
        foregroundColor: dark ? MdColors.darkText : const Color(0xff232933),
        backgroundColor: flat
            ? (open ? const Color(0x14000000) : null)
            : widget.floating
                ? const Color(0xeef7f8fa)
                : dark
                    ? MdColors.darkControl
                    : const Color(0xffdfe2e5),
        minimumSize: flat ? const Size(84, 28) : const Size(74, 22),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.symmetric(horizontal: flat ? 10 : 8),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(isMacOS ? 5 : (flat ? 5 : 12)),
        ),
        textStyle: TextStyle(
          fontSize: flat ? 13 : 12,
          fontWeight: flat ? FontWeight.w400 : FontWeight.w600,
        ),
      ),
      onPressed: _loading
          ? null
          : () {
              if (controller.isOpen) {
                controller.close();
              } else {
                _open(controller);
              }
            },
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (flat) ...[
            const MdOpenIcon(Icons.tune_rounded, size: 16),
            const SizedBox(width: 6),
          ],
          Text(tr('控制中心')),
        ],
      ),
    );
  }
}

_Item _item(
  String label, {
  required VoidCallback? onPressed,
  IconData? icon,
  bool? checked,
  Color? color,
  String? hint,
  String? subtitle,
}) =>
    _Item(label,
        onPressed: onPressed,
        icon: icon,
        checked: checked,
        color: color,
        hint: hint,
        subtitle: subtitle);

_Sub _submenu(String label, IconData icon, List<_Node> children) =>
    _Sub(label, icon, children);

/// Section title inside a submenu (键盘 / 鼠标 / 麦克风).
_Header _header(String label) => _Header(label);

Widget _widget(_Node node, bool dark, [ValueChanged<VoidCallback>? select]) =>
    switch (node) {
      _Sep() => dark
          ? const Divider(indent: 31, endIndent: 17, color: MdColors.darkBorder)
          : _sepWidget,
      _Header(:final label) => Padding(
          padding: _mac
              ? const EdgeInsets.fromLTRB(31, 6, 14, 2)
              : const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Text(label,
              style: TextStyle(
                  fontSize: _mac ? 11 : 12,
                  fontWeight: FontWeight.w600,
                  color: dark ? MdColors.darkSecondary : _menuSubtle)),
        ),
      _Sub(:final label, :final icon, :final children) => _row(_mac
          ? SubmenuButton(
              style: _itemStyleFor(dark),
              menuStyle: _menuStyleFor(dark),
              alignmentOffset: const Offset(6, -4),
              leadingIcon: _lead(MdOpenIcon(icon, size: _menuIcon)),
              trailingIcon: const _Chevron(),
              menuChildren:
                  children.map((node) => _widget(node, dark, select)).toList(),
              child: Text(label),
            )
          // Flutter draws its own filled ▶ after a submenu label (not
          // replaceable on CI's Flutter 3.24): hide it through the icon
          // colour and paint the UU chevron in its 24 px slot instead.
          : Stack(alignment: Alignment.centerRight, children: [
              SubmenuButton(
                style: _itemStyleFor(dark).copyWith(
                    iconColor:
                        const WidgetStatePropertyAll(Colors.transparent)),
                menuStyle: _menuStyleFor(dark),
                alignmentOffset: const Offset(5, -5),
                leadingIcon:
                    _lead(MdOpenIcon(icon, size: _menuIcon, color: _menuText)),
                menuChildren:
                    children.map((node) => _widget(node, dark, select)).toList(),
                child: Text(label),
              ),
              const IgnorePointer(
                  child: Padding(
                      padding: EdgeInsets.only(right: 18), child: _Chevron())),
            ])),
      _Item(subtitle: final String subtitle) => _row(MenuItemButton(
          style: _itemStyleFor(dark).copyWith(
            minimumSize: WidgetStatePropertyAll(
                _mac ? const Size(0, 40) : const Size(268, 46)),
            padding: WidgetStatePropertyAll(EdgeInsets.only(
                left: 8, right: _mac ? 14 : 12, top: 4, bottom: 4)),
          ),
          leadingIcon: _lead(null),
          onPressed: select == null || node.onPressed == null
              ? node.onPressed
              : () => select(node.onPressed!),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(node.label),
              const SizedBox(height: 2),
              Builder(
                builder: (context) => Text(subtitle,
                    style: TextStyle(
                        fontSize: _mac ? 11 : 12,
                        color: DefaultTextStyle.of(context).style.color ==
                                Colors.white
                            ? Colors.white
                            : dark
                                ? MdColors.darkSecondary
                                : _menuSubtle)),
              ),
            ],
          ),
        )),
      _Item(
        :final label,
        :final onPressed,
        :final icon,
        :final checked,
        :final color,
        :final hint
      ) =>
        _row(MenuItemButton(
          style: color == null || !_mac
              ? _itemStyleFor(dark)
              : _itemStyleFor(dark).copyWith(
                  foregroundColor: WidgetStateProperty.resolveWith(
                      (states) => _active(states) ? Colors.white : color)),
          // UU: Windows marks the chosen option with a bullet, macOS with a
          // check. Both use the same action glyphs.
          leadingIcon: _lead(checked == true
              ? Text(_mac ? '✓' : '•',
                  textAlign: _mac ? TextAlign.left : TextAlign.center,
                  style: TextStyle(fontSize: _mac ? 13 : 14))
              : checked == null && icon != null
                  ? MdOpenIcon(icon,
                      size: _menuIcon, color: _mac ? null : color ?? _menuText)
                  : null),
          trailingIcon: hint == null ? null : _Hint(hint),
          onPressed: select == null || onPressed == null
              ? onPressed
              : () => select(onPressed),
          child: Text(label, style: _mac ? null : TextStyle(color: color)),
        )),
    };

/// Maps control-center Material icons to SF Symbol names that md_symbols.h
/// renders with Segoe Fluent Icons / Segoe MDL2 Assets on Windows.
String? _winMenuSymbol(IconData? icon) {
  if (icon == null) return null;
  if (icon == Icons.monitor_outlined) return 'display';
  if (icon == Icons.zoom_in) return 'magnifyingglass';
  if (icon == Icons.skip_next) return 'arrow.right';
  if (icon == Icons.image_outlined) return 'photo';
  if (icon == Icons.crop_square) return 'rectangle.on.rectangle';
  if (icon == Icons.volume_up_outlined) return 'speaker.wave.2';
  if (icon == Icons.shield_outlined) return 'shield';
  if (icon == Icons.keyboard_outlined) return 'keyboard';
  if (icon == Icons.build_outlined) return 'wrench';
  if (icon == Icons.tune) return 'slider.horizontal.3';
  if (icon == Icons.lock_open_rounded) return 'lock.open';
  if (icon == Icons.password_rounded) return 'key';
  if (icon == Icons.visibility_off_outlined) return 'eye.slash';
  if (icon == Icons.more_horiz) return 'ellipsis';
  if (icon == Icons.fullscreen) return 'arrow.up.left.and.arrow.down.right';
  if (icon == Icons.fullscreen_exit) {
    return 'arrow.down.right.and.arrow.up.left';
  }
  if (icon == Icons.logout) return 'rectangle.portrait.and.arrow.right';
  return null;
}

/// Serialises the tree for the native popup menu; ids index into [actions].
List<Map<String, Object?>> _native(
        List<_Node> nodes, List<VoidCallback> actions) =>
    [
      for (final node in nodes)
        switch (node) {
          _Sep() => {'t': 'sep'},
          _Header(:final label) => {'t': 'header', 'label': label},
          _Sub(:final label, :final icon, :final children) => {
              't': 'sub',
              'label': label,
              if (isWindows && _winMenuSymbol(icon) != null)
                'symbol': _winMenuSymbol(icon),
              if ((isWindows || isMacOS) &&
                  MdOpenIcon.assetNameFor(icon) != null)
                'openIcon': MdOpenIcon.assetNameFor(icon),
              'children': _native(children, actions)
            },
          _Item() => {
              't': 'item',
              'id': node.onPressed == null
                  ? -1
                  : (actions..add(node.onPressed!)).length - 1,
              'label': node.label,
              'enabled': node.onPressed != null,
              if (isWindows &&
                  node.checked == null &&
                  _winMenuSymbol(node.icon) != null)
                'symbol': _winMenuSymbol(node.icon),
              if ((isWindows || isMacOS) &&
                  node.checked == null &&
                  MdOpenIcon.assetNameFor(node.icon) != null)
                'openIcon': MdOpenIcon.assetNameFor(node.icon),
              if (node.checked == true) 'checked': true,
              if (node.hint != null) 'hint': node.hint,
              if (node.subtitle != null) 'subtitle': node.subtitle,
              if (node.color == _menuExit) 'destructive': true,
            },
        },
    ];

Future<void> showMdRemoteControlMenu(
  BuildContext context,
  FFI ffi,
  MyDeskSessionState session, {
  required Future<int?> Function(List<Map<String, Object?>>) present,
  required bool Function() current,
  Future<void> Function(VoidCallback)? confirmLock,
  Future<void> Function(VoidCallback)? customQuality,
}) async {
  Future<void>? followup;
  VoidCallback Function(VoidCallback)? wrap(
    Future<void> Function(VoidCallback)? run,
  ) {
    if (run == null) return null;
    return (action) => () {
          followup = run(action);
        };
  }

  final nodes = await _SessionMenu(context, ffi, session,
          confirmLock: wrap(confirmLock), customQuality: wrap(customQuality))
      .load();
  if (!current()) return;
  final actions = <VoidCallback>[];
  final chosen = await present(_native(nodes, actions));
  if (!current() || chosen == null || chosen < 0 || chosen >= actions.length) {
    return;
  }
  actions[chosen]();
  await followup;
}

Future<VoidCallback?> _windowsTitleMenu(BuildContext context, List<_Node> nodes) {
  return showGeneralDialog<VoidCallback>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: Duration.zero,
    pageBuilder: (dialog, _, __) {
      void pick(VoidCallback action) {
        if (dialog.mounted && ModalRoute.of(dialog)?.isCurrent == true) {
          Navigator.of(dialog).pop(action);
        }
      }

      return LayoutBuilder(builder: (_, bounds) {
        // The native bar sits above the Flutter viewport. Leave room for
        // three caption buttons, their separator and the tools margin.
        final inset = (bounds.maxWidth - 300).clamp(0.0, 3 * 46.0 + 8 + 4);
        return Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: EdgeInsets.fromLTRB(4, 3, inset.toDouble(), 4),
            child: Material(
              color: const Color(0xfaffffff),
              elevation: 6,
              borderRadius: BorderRadius.circular(7),
              clipBehavior: Clip.antiAlias,
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: IntrinsicWidth(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final node in nodes) _widget(node, false, pick)],
                  ),
                ),
              ),
            ),
          ),
        );
      });
    },
  );
}

/// The native title bar shares the floating ball menu. Windows also folds
/// the former display picker and session shortcuts into this menu.
Future<void> showMdTitleBarControlCenter(
  BuildContext context,
  FFI? ffi,
  MyDeskSessionState session, {
  required Future<int?> Function(List<Map<String, Object?>>) present,
  Future<({bool available, int? value})> Function(List<Map<String, Object?>>)?
      windowsPanel,
  required bool Function() current,
  required FutureOr<void> Function() onExit,
  List<(String, FutureOr<void> Function()?, bool)> screens = const [],
  List<(String, FutureOr<void> Function()?, bool)> extra = const [],
  Future<void> Function(VoidCallback)? customQuality,
  Future<void> Function(VoidCallback)? confirmLock,
}) async {
  Future<void>? followup;
  final ready = ffi != null && !ffi.closed && !ffi.ffiModel.waitForFirstImage.value;
  List<_Node> entries(List<(String, FutureOr<void> Function()?, bool)> rows) => [
        for (final (label, run, checked) in rows)
          _item(label, checked: checked ? true : null,
              onPressed: run == null ? null : () => followup = Future.sync(run)),
      ];
  final nodes = ready
      ? await _SessionMenu(context, ffi, session,
              screens: entries(screens),
              extra: entries(extra),
              customQuality: customQuality == null
                  ? null
                  : (action) => () => followup = customQuality(action),
              confirmLock: confirmLock == null
                  ? null
                  : (action) => () => followup = confirmLock(action))
          .load()
      : const <_Node>[];
  if (!current()) return;
  final fullscreen = stateGlobal.fullscreen.value;
  final actions = <VoidCallback>[];
  final menu = <_Node>[
    ...nodes,
    if (!ready) ...entries(extra),
    if (nodes.isNotEmpty || extra.isNotEmpty) _sep,
    _item(
      fullscreen ? tr('退出全屏幕') : tr('进入全屏幕'),
      icon: fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
      hint: ready ? _shortcutHint(kShortcutActionToggleFullscreen) : null,
      onPressed: () => stateGlobal.setFullscreen(!fullscreen),
    ),
    if (_mac) _sep,
    _item(tr('退出远控'),
        icon: Icons.logout, color: _menuExit, onPressed: () => onExit()),
  ];
  final items = _native(menu, actions);
  final int? chosen;
  if (isWindows && ready) {
    final result = await windowsPanel?.call(items);
    if (!current()) return;
    if (result == null || !result.available) {
      final action = await _windowsTitleMenu(context, menu);
      if (action == null || !current()) return;
      action();
      await followup;
      return;
    }
    chosen = result.value;
  } else {
    chosen = await present(items);
  }
  if (!current() || chosen == null || chosen < 0 || chosen >= actions.length) {
    return;
  }
  actions[chosen]();
  await followup;
}

_Item _toggle(String label, TToggleMenu menu) => _item(
      label,
      checked: menu.value,
      onPressed: menu.onChanged == null
          ? null
          : () => menu.onChanged?.call(!menu.value),
    );

_Item _radio(String label, TRadioMenu<String> menu) => _item(
      label,
      checked: menu.value == menu.groupValue,
      onPressed: menu.onChanged == null
          ? null
          : () => menu.onChanged?.call(menu.value),
    );

class _SessionMenu {
  _SessionMenu(this.context, this.ffi, this.session,
      {this.confirmLock,
      this.customQuality,
      this.screens = const [],
      this.extra = const []});

  final List<_Node> screens;
  final List<_Node> extra;

  final BuildContext context;
  final FFI ffi;
  final MyDeskSessionState session;
  final VoidCallback Function(VoidCallback)? confirmLock;
  final VoidCallback Function(VoidCallback)? customQuality;

  SessionID get sid => ffi.sessionId;
  String get id => ffi.id;
  FfiModel get model => ffi.ffiModel;
  PeerInfo get pi => model.pi;

  Future<List<_Node>> load() async {
    final controls = toolbarControls(context, id, ffi);
    final (
      views,
      quality,
      toggles,
      scale,
      keyboard,
      fpsOption,
      publicServer,
      customQuality,
    ) = await (
      toolbarViewStyle(context, id, ffi),
      toolbarImageQuality(context, id, ffi),
      toolbarDisplayToggle(context, id, ffi),
      getSessionCustomScalePercent(sid),
      bind.sessionGetKeyboardMode(sessionId: sid),
      bind.sessionGetOption(sessionId: sid, arg: 'custom-fps'),
      bind.mainIsUsingPublicServer(),
      bind.sessionGetCustomImageQuality(sessionId: sid),
    ).wait;
    final fps = int.tryParse(fpsOption ?? '') ?? kDefaultFps.toInt();
    if (!context.mounted || ffi.closed) return [];
    final direct =
        ConnectionTypeState.find(id).direct.value == ConnectionType.strDirect;

    final window = <_Node>[
      for (final menu in views)
        if (menu.value == kRemoteViewStyleAdaptive) _radio(tr('自适应'), menu),
      for (final menu in views)
        if (menu.value == kRemoteViewStyleOriginal)
          _radio(tr('实际大小 1:1'), menu),
    ];
    final display = pi.tryGetDisplayIfNotAllDisplay();
    final displayIndex = pi.currentDisplay;
    // UU Control.Menu.playVoice: a "play remote sound" check, i.e. not muted.
    final mute = toggles
        .where((menu) => menu.actionId == kShortcutActionToggleMute)
        .firstOrNull;
    final sound = mute == null
        ? null
        : _item(
            tr('播放被控端声音'),
            checked: !mute.value,
            onPressed: mute.onChanged == null
                ? null
                : () => mute.onChanged?.call(!mute.value),
          );
    final lockAfter = _displayToggle(
      toggles,
      kShortcutActionToggleLockAfterSessionEnd,
      tr('远程结束后，被控端自动锁屏'),
    );
    final network = _displayToggle(
      toggles,
      kShortcutActionToggleQualityMonitor,
      tr('显示网络状态'),
    );
    final lock = _control(controls, kShortcutActionInsertLock);
    final lockAction = lock == null ? null : confirmLock?.call(lock) ?? lock;
    final sas = _control(controls, kShortcutActionSendCtrlAltDel);
    // UU 安全: unlock, then the session-end protections, then 防窥.
    final unlockItems = _unlockItems();
    final privacy = _privacy();
    final security = <_Node>[
      ...unlockItems,
      if (unlockItems.isNotEmpty && (lockAfter != null || lock != null)) _sep,
      if (lockAfter != null) lockAfter,
      if (lockAction != null) _item(tr('锁定被控端'), onPressed: lockAction),
      if (privacy.isNotEmpty) ...[_sep, ...privacy],
    ];
    final peripherals = _peripherals(keyboard, sas);
    final transfer = controls
        .where(
          (menu) => switch (menu.child) {
            Text(:final data) => data == translate('Transfer file'),
            _ => false,
          },
        )
        .firstOrNull
        ?.onPressed;

    final screenshot = _control(controls, kShortcutActionScreenshot);
    final refresh = _control(controls, kShortcutActionRefresh);
    final typeClipboard =
        _control(controls, kShortcutActionSendClipboardKeystrokes);
    final blockInput = _control(controls, kShortcutActionToggleBlockInput);
    final fileCopyPaste = _displayToggle(
        toggles, kShortcutActionToggleEnableFileCopyPaste, tr('复制粘贴文件'));
    final tools = <_Node>[
      if (transfer != null) _item(tr('文件传输'), onPressed: transfer),
      if (fileCopyPaste != null) fileCopyPaste,
      if (screenshot != null)
        _item(tr('截图'),
            hint: _shortcutHint(kShortcutActionScreenshot),
            onPressed: screenshot),
      if (refresh != null)
        _item(tr('刷新画面'),
            hint: _shortcutHint(kShortcutActionRefresh), onPressed: refresh),
      if (typeClipboard != null)
        _item(tr('发送剪贴板内容为按键'), onPressed: typeClipboard),
      if (blockInput != null)
        _item(tr('屏蔽被控端输入'),
            checked: BlockInputState.find(id).value, onPressed: blockInput),
    ];

    final resolutions =
        display == null ? <_Node>[] : _resolutions(displayIndex, display);
    return [
      _submenu(
        // UU Mac (Control.Menu.switchScreen) shows a bare 显示屏 here, which
        // keeps the native menu as narrow as UU's.
        display == null || _mac
            ? tr('显示屏')
            : myDeskDisplayLabel(displayIndex, display),
        Icons.monitor_outlined,
        // UU: resolutions live inside the display submenu, then zoom.
        [
          if (screens.isNotEmpty) ...[...screens, _sep],
          ...resolutions,
          if (resolutions.isNotEmpty) _sep,
          _submenu(tr('缩放'), Icons.zoom_in, _scale(views, window, scale)),
        ],
      ),
      // UU Windows lists 切换下一个屏幕 (Ctrl+Alt+→) even for one display.
      if ((!_mac || pi.displays.length > 1) && myDeskCanSwitchDisplay(ffi))
        _item(
          tr('切换下一个屏幕'),
          icon: Icons.skip_next,
          hint: _shortcutHint(kShortcutActionSwitchDisplayNext),
          // A single display makes this a no-op (switchDisplayBy).
          onPressed: () =>
              ffi.shortcutModel.onTriggered(kShortcutActionSwitchDisplayNext),
        ),
      ..._virtualScreens(),
      _sep,
      _submenu(
        tr('画质'),
        Icons.image_outlined,
        _quality(quality, toggles, fps, publicServer, direct,
            customQuality?.firstOrNull),
      ),
      _submenu(tr('窗口'), Icons.crop_square, window),
      if (sound != null) _submenu(tr('声音'), Icons.volume_up_outlined, [sound]),
      if (security.isNotEmpty)
        _submenu(tr('安全'), Icons.shield_outlined, security),
      if (peripherals.isNotEmpty)
        _submenu(tr('外设'), Icons.keyboard_outlined, peripherals),
      _submenu(tr('工具'), Icons.build_outlined, [
        ...tools,
        if (tools.isNotEmpty) _sep,
        if (model.keyboard &&
            versionCmp(pi.version, '1.2.0') >= 0 &&
            bind.mainGetBuildinOption(
                  key: kOptionHideToolbarKeyboardSettings,
                ) !=
                'Y')
          _item(
            tr('启用观看模式'),
            checked: model.viewOnly,
            onPressed: () =>
                ffi.shortcutModel.onTriggered(kShortcutActionToggleViewOnly),
          ),
        _item(
          tr('显示工具栏'),
          checked: !session.hide.value,
          hint: _shortcutHint(kShortcutActionToggleToolbar),
          onPressed: () => session.switchHide(sid),
        ),
      ]),
      _submenu(tr('更多'), Icons.more_horiz, [
        if (extra.isNotEmpty) ...[...extra, _sep],
        if (network != null) network,
        _item(
          tr('全屏状态隐藏悬浮球'),
          checked: myDeskHideFloatingBall.value,
          hint: mdFloatingBallShortcut,
          onPressed: () {
            final hide = !myDeskHideFloatingBall.value;
            setMyDeskHideFloatingBall(hide);
            // UU FloatingBall.Tips.Enable + FloatingBall.gShowOrHide.
            if (hide) {
              showToast(tr('开启后，全屏状态下不显示悬浮球。可使用 {0} 显示或隐藏',
                  [mdFloatingBallShortcut]));
            }
          },
        ),
      ]),
    ];
  }

  /// UU 创建虚拟屏幕 / 删除虚拟屏, backed by the IDD driver our Windows
  /// installer ships. macOS peers only get one when they have no display.
  List<_Node> _virtualScreens() {
    if (!showVirtualDisplayMenu(ffi) || !model.keyboard || model.viewOnly) {
      return const [];
    }
    final privacy = PrivacyModeState.find(ffi.id).value.isNotEmpty;
    final List<int> rustdesk =
        pi.isRustDeskIdd ? pi.RustDeskVirtualDisplays : const <int>[];
    final count =
        pi.isRustDeskIdd ? rustdesk.length : pi.amyuniVirtualDisplayCount;
    void toggle(int index, bool on) => bind.sessionToggleVirtualDisplay(
        sessionId: sid, index: index, on: on);
    return [
      _item(
        tr('创建虚拟屏幕'),
        icon: Icons.add_to_queue_outlined,
        onPressed: privacy
            ? null
            : () {
                if (count >= kMaxVirtualDisplayCount) {
                  showToast(tr('当前虚拟屏已达上限'));
                } else if (pi.isRustDeskIdd) {
                  final free = List.generate(
                          kMaxVirtualDisplayCount, (i) => i + 1)
                      .firstWhere((i) => !rustdesk.contains(i));
                  toggle(free, true);
                } else {
                  toggle(0, true);
                }
              },
      ),
      if (count > 0)
        _item(
          tr('删除虚拟屏'),
          icon: Icons.remove_from_queue_outlined,
          onPressed: privacy
              ? null
              : () {
                  if (pi.displays.length <= count) {
                    showToast(tr('当前远程连接仅有该虚拟屏，无法删除。'));
                  } else if (pi.isRustDeskIdd) {
                    toggle(rustdesk.reduce((a, b) => a > b ? a : b), false);
                  } else {
                    toggle(0, false);
                  }
                },
        ),
    ];
  }

  VoidCallback? _control(List<TTextMenu> controls, String action) =>
      controls.where((menu) => menu.actionId == action).firstOrNull?.onPressed;

  _Node? _displayToggle(
    List<TToggleMenu> toggles,
    String action,
    String label,
  ) {
    final menu = toggles.where((menu) => menu.actionId == action).firstOrNull;
    return menu == null ? null : _toggle(label, menu);
  }

  List<_Node> _resolutions(int index, Display display) {
    if (!model.keyboard ||
        (!display.isVirtualDisplayResolution && pi.resolutions.length < 2)) {
      return [];
    }
    final original = pi.resolutions.any(
      (size) =>
          size.width == display.originalWidth &&
          size.height == display.originalHeight,
    );
    final currentW = (display.width / display.scale).round();
    final currentH = (display.height / display.scale).round();

    void change(int width, int height) {
      if (ffi.closed || pi.currentDisplay != index) return;
      bind.sessionChangeResolution(
        sessionId: sid,
        display: index,
        width: width,
        height: height,
      );
    }

    // UU 跟随当前显示屏: the remote takes this computer's main-display size
    // (any size on a virtual display, otherwise an exact supported mode).
    Resolution? local;
    try {
      final main = jsonDecode(bind.mainGetMainDisplay());
      final w = main['w'], h = main['h'];
      if (w is int && h is int) local = Resolution(w, h);
    } catch (_) {}
    final fitLocal = local == null
        ? null
        : display.isVirtualDisplayResolution
            ? local
            : pi.resolutions
                .where(
                    (r) => r.width == local!.width && r.height == local.height)
                .firstOrNull;

    return [
      _item(
        tr('跟随当前显示屏'),
        checked: fitLocal != null &&
            fitLocal.width == currentW &&
            fitLocal.height == currentH,
        hint: local == null ? null : '${local.width}×${local.height}',
        onPressed: fitLocal == null
            ? null
            : () => change(fitLocal.width, fitLocal.height),
      ),
      if (original)
        _item(
          tr('跟随被控端'),
          checked: display.isOriginalResolution,
          hint: '${display.originalWidth}×${display.originalHeight}',
          onPressed: () =>
              change(display.originalWidth, display.originalHeight),
        ),
      if (pi.resolutions.isNotEmpty)
        _submenu(tr('其他分辨率'), Icons.monitor_outlined, [
          for (final size in pi.resolutions)
            _item(
              '${size.width}×${size.height}',
              checked: size.width == currentW && size.height == currentH,
              onPressed: () => change(size.width, size.height),
            ),
        ]),
      if (pi.platform == kPeerPlatformMacOS)
        _item(
          tr('因系统限制，非 Mac 内建屏部分分辨率无法设置。'),
          onPressed: null,
        ),
    ];
  }

  List<_Node> _scale(
    List<TRadioMenu<String>> views,
    List<_Node> window,
    int scale,
  ) {
    final custom = views.firstWhere(
      (menu) => menu.value == kRemoteViewStyleCustom,
    );
    final percents = {
      ...[100, 125, 150, 175, 200],
      scale,
    }.toList()
      ..sort();
    return [
      ...window,
      _submenu(tr('自定义缩放'), Icons.zoom_in, [
        for (final percent in percents)
          _item(
            '$percent%',
            checked: custom.groupValue == custom.value && scale == percent,
            onPressed: () async {
              await bind.sessionSetFlutterOption(
                sessionId: sid,
                k: kCustomScalePercentKey,
                v: '$percent',
              );
              if (!ffi.closed) custom.onChanged?.call(custom.value);
            },
          ),
      ]),
    ];
  }

  List<_Node> _quality(
    List<TRadioMenu<String>> quality,
    List<TToggleMenu> toggles,
    int fps,
    bool publicServer,
    bool direct,
    int? customValue,
  ) {
    final preferred = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
    final automaticPreset = isMacOS && preferred != kRemoteImageQualityCustom
        ? preferred
        : kRemoteImageQualityBalanced;
    final auto = quality
            .where((menu) => menu.value == automaticPreset)
            .firstOrNull ??
        quality.firstWhere((menu) => menu.value == kRemoteImageQualityBalanced);
    final custom = quality
        .where((menu) => menu.value == kRemoteImageQualityCustom)
        .firstOrNull;
    void editQuality() {
      if (custom != null) custom.onChanged?.call(custom.value);
    }

    final group = quality.firstOrNull?.groupValue;
    final isCustom = group == kRemoteImageQualityCustom;
    final trueColor = toggles
        .where((menu) => menu.actionId == kShortcutActionToggleTrueColor)
        .firstOrNull;
    final fpsAllowed =
        (!publicServer || direct) && versionCmp(pi.version, '1.2.0') >= 0;
    // Bitrate above 100 % needs a 1.2.2+ peer off the public server.
    final allowMore =
        (!publicServer || direct) && versionCmp(pi.version, '1.2.2') >= 0;

    // UU Control.Menu.Quality.*: 原画 / 蓝光 / 超清 / 高清 / 省流 map onto
    // custom bitrate ratios (custom quality q → ratio q/50); 自动 keeps the
    // adaptive preset. Resolution caps come from the controlled side later.
    // UU: 原画 / 超清 / 高清, roughly 30 / 14 / 8 Mbps at 1080p.
    final tiers = <(String, int)>[
      (tr('原画'), allowMore ? 150 : 100),
      (tr('超清'), allowMore ? 75 : 60),
      (tr('高清'), allowMore ? 40 : 35),
    ];
    Future<void> keepFps() async {
      // A non-custom preset resets the peer to 30 fps; re-send the choice.
      if (fpsAllowed && fps != kDefaultFps.toInt()) {
        await bind.sessionSetCustomFps(sessionId: sid, fps: fps);
      }
    }

    Future<void> pickTier(int value) async {
      await bind.sessionSetCustomImageQuality(sessionId: sid, value: value);
      await bind.sessionSetImageQuality(
          sessionId: sid, value: kRemoteImageQualityCustom);
      await keepFps();
    }

    final known = tiers.any((t) => t.$2 == customValue);
    final fpsItems = [
      if (fpsAllowed)
        // UU Control.Menu.FrameLimit: 144 / 90 / 60 (推荐) / 30.
        for (final value in [30, 60, 90, 144])
          _item(
            tr('{0} 帧', [value]),
            checked: value == fps,
            hint: value == 60 ? tr('推荐') : null,
            onPressed: () =>
                bind.sessionSetCustomFps(sessionId: sid, fps: value),
          ),
    ];
    return [
      _item(
        tr('自动'),
        checked: !isCustom,
        onPressed: () async {
          await bind.sessionSetImageQuality(sessionId: sid, value: auto.value);
          await keepFps();
        },
      ),
      for (final (label, value) in tiers)
        _item(
          label,
          checked: isCustom && customValue == value,
          onPressed: () => pickTier(value),
        ),
      if (custom != null)
        _submenu(tr('自定义'), Icons.tune, [
          _item(
            tr('启用自定义码率'),
            checked: isCustom && !known,
            onPressed: customQuality?.call(editQuality) ?? editQuality,
          ),
        ]),
      // UU: frame rates sit inline, highest first, between dividers.
      if (fpsItems.isNotEmpty) ...[
        _sep,
        ...fpsItems.reversed,
      ],
      // UU: 真彩 / 常规色彩 as a radio pair.
      if (trueColor != null) ...[
        _sep,
        _item(
          tr('真彩'),
          checked: trueColor.value,
          onPressed: trueColor.onChanged == null || trueColor.value
              ? null
              : () => trueColor.onChanged?.call(true),
        ),
        _item(
          tr('常规色彩'),
          checked: !trueColor.value,
          onPressed: trueColor.onChanged == null || !trueColor.value
              ? null
              : () => trueColor.onChanged?.call(false),
        ),
      ],
      if (direct) ...[
        _sep,
        _item(
          tr('使用安全中转连接'),
          subtitle: tr('画面卡顿时，可提升流畅度，仅本次远控生效。'),
          onPressed: () => model.reconnect(ffi.dialogManager, sid, true),
        ),
      ],
    ];
  }

  // 解锁被控端 / 锁屏密码 (Windows and macOS peers, remote control only).
  List<_Node> _unlockItems() {
    final unlock = ffi.autoUnlock;
    if (unlock == null ||
        model.viewOnly ||
        !mdOsPasswordSupported(pi.platform)) {
      return [];
    }
    final name = myDeskDeviceName(id, ffi);
    final locked = switch (unlock.state) {
      MdAutoUnlockState.locked ||
      MdAutoUnlockState.failed ||
      MdAutoUnlockState.needsPassword =>
        true,
      _ => false,
    };
    return [
      if (locked)
        _item(
          tr('解锁被控端'),
          icon: Icons.lock_open_rounded,
          onPressed:
              model.keyboard ? () => mdUnlockSession(context, ffi, name) : null,
        ),
      _item(
        unlock.hasSavedPassword ? tr('锁屏密码（已保存）') : tr('锁屏密码…'),
        icon: Icons.password_rounded,
        onPressed: () => mdEditOsPassword(context, id, name),
      ),
    ];
  }

  List<_Node> _privacy() {
    final privacy = PrivacyModeState.find(id);
    if (privacy.value.isEmpty &&
        (!pi.features.privacyMode || !model.keyboard)) {
      return [];
    }
    final options = toolbarPrivacyMode(privacy, context, id, ffi);
    return switch (options.length) {
      0 => [],
      1 => [_toggle(tr('被控端防窥模式'), options.single)],
      _ => [
          _submenu(tr('被控端防窥模式'), Icons.visibility_off_outlined, [
            for (final menu in options)
              _toggle(_menuLabel(menu.child, tr('防窥模式')), menu),
          ]),
        ],
    };
  }

  List<_Node> _peripherals(String? keyboard, VoidCallback? sas) {
    final enabled = model.keyboard && !model.viewOnly;
    final modeLabels = {
      kKeyMapMode: tr('映射模式'),
      kKeyTranslateMode: tr('翻译模式'),
      kKeyLegacyMode: tr('兼容模式'),
    };
    final modes = modeLabels.keys
        .where(
          (mode) =>
              (!pi.isWayland || mode == kKeyMapMode) &&
              bind.sessionIsKeyboardModeSupported(sessionId: sid, mode: mode),
        )
        .toList();
    if (isInputSourceFlutter && modes.contains(kKeyMapMode)) {
      modes.retainWhere((mode) => mode == kKeyMapMode);
    } else if (isInputSourceFlutter && modes.contains(kKeyLegacyMode)) {
      modes.retainWhere((mode) => mode == kKeyLegacyMode);
    }
    final mouse = toolbarKeyboardToggles(ffi);
    // UU 鼠标模式: 使用主控端鼠标 / 使用被控端鼠标 (relative "game" mouse).
    final gameMouse = mouse
        .where((menu) => _menuLabel(menu.child, '') ==
            translate('Relative mouse mode'))
        .firstOrNull;
    if (gameMouse != null) mouse.remove(gameMouse);
    final relative = ffi.inputModel.relativeMouseMode.value;
    void setGameMouse(bool on) {
      if (on != ffi.inputModel.relativeMouseMode.value) {
        gameMouse?.onChanged?.call(on);
      }
    }

    return [
      if ((model.keyboard && modes.isNotEmpty) || sas != null)
        _header(tr('键盘')),
      if (model.keyboard && modes.isNotEmpty)
        _submenu(tr('键盘模式'), Icons.keyboard_outlined, [
          for (final mode in modes)
            _item(
              modeLabels[mode]!,
              checked: mode == (keyboard ?? kKeyLegacyMode),
              onPressed: enabled
                  ? () async {
                      await bind.sessionSetKeyboardMode(
                        sessionId: sid,
                        value: mode,
                      );
                      if (!ffi.closed) {
                        await ffi.inputModel.updateKeyboardMode();
                      }
                    }
                  : null,
            ),
        ]),
      if (sas != null) _item(tr('发送 Ctrl+Alt+Del'), onPressed: sas),
      if (mouse.isNotEmpty || gameMouse != null) ...[
        _sep,
        _header(tr('鼠标')),
      ],
      if (gameMouse != null)
        _submenu(tr('鼠标模式'), Icons.mouse_outlined, [
          _item(tr('使用主控端鼠标'),
              checked: !relative,
              onPressed: enabled ? () => setGameMouse(false) : null),
          _item(tr('使用被控端鼠标'),
              checked: relative,
              onPressed: enabled ? () => setGameMouse(true) : null),
        ]),
      for (final menu in mouse)
        _toggle(_menuLabel(menu.child, tr('鼠标选项')), menu),
      if (enabled && ffi.ffiModel.pi.platform != kPeerPlatformAndroid) ...[
        _sep,
        _header(tr('麦克风')),
        _item(tr('开启麦克风'),
            checked: mdMicOn(ffi),
            onPressed: () => mdSetMic(ffi, !mdMicOn(ffi))),
      ],
    ];
  }
}

String _menuLabel(Widget child, String fallback) => switch (child) {
      Text(data: final String label) => label,
      _ => fallback,
    };


/// UU Mac title bar shield: the 安全状态 popover. Rows carry live values;
/// [act] runs a row's change without closing the popover.
class MdSecurityPanel {
  MdSecurityPanel(this.context, this.ffi);

  final BuildContext context;
  final FFI ffi;
  final _actions = <String, void Function(Object?)>{};

  void act(String id, Object? value) => _actions[id]?.call(value);

  Future<Map<String, Object?>> state() async {
    final id = ffi.id;
    final pi = ffi.ffiModel.pi;
    final toggles = await toolbarDisplayToggle(context, id, ffi);
    _actions.clear();
    final rows = <Map<String, Object?>>[];
    if (!context.mounted || ffi.closed) return {'rows': rows};

    final privacy = PrivacyModeState.find(id);
    final options = privacy.value.isEmpty &&
            (!pi.features.privacyMode || !ffi.ffiModel.keyboard)
        ? const <TToggleMenu>[]
        : toolbarPrivacyMode(privacy, context, id, ffi);
    if (options.isNotEmpty) {
      final active = options.where((menu) => menu.value).firstOrNull;
      final on = active != null || privacy.value.isNotEmpty;
      final row = <String, Object?>{
        'id': 'privacy',
        'symbol': 'eye.slash',
        'label': tr('防窥模式'),
        'subtitle': on ? tr('被控端屏幕已熄屏，彻底防护隐私') : tr('开启后被控端屏幕熄屏，保护隐私'),
      };
      if (options.length == 1) {
        final menu = options.single;
        row.addAll({'type': 'toggle', 'on': menu.value, 'enabled': menu.onChanged != null});
        _actions['privacy'] = (value) => menu.onChanged?.call(value == true);
      } else {
        row.addAll({
          'type': 'choice',
          'value': active == null ? tr('关闭') : _menuLabel(active.child, tr('防窥模式')),
          'options': [
            {'id': 0, 'label': tr('关闭'), 'checked': active == null},
            for (final (index, menu) in options.indexed)
              {
                'id': index + 1,
                'label': _menuLabel(menu.child, tr('防窥模式')),
                'checked': menu.value,
              },
          ],
        });
        _actions['privacy'] = (value) {
          final index = value is int ? value : -1;
          if (index == 0) {
            active?.onChanged?.call(false);
          } else if (index > 0 && index <= options.length) {
            options[index - 1].onChanged?.call(true);
          }
        };
      }
      rows.add(row);
    }

    final lock = toggles
        .where((menu) => menu.actionId == kShortcutActionToggleLockAfterSessionEnd)
        .firstOrNull;
    if (lock != null) {
      rows.add({
        'id': 'lock',
        'type': 'toggle',
        'symbol': 'lock',
        'label': tr('自动锁屏'),
        'subtitle': tr('结束远程自动锁屏'),
        'on': lock.value,
        'enabled': lock.onChanged != null,
      });
      _actions['lock'] = (value) => lock.onChanged?.call(value == true);
    }
    return {
      'title': tr('安全状态'),
      'badge': tr('已防护'),
      'empty': tr('连接已加密'),
      'rows': rows,
    };
  }
}
