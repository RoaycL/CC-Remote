// Shortcut recording dialog in the shared MyDesk dialog chrome. Replaces the
// upstream Material AlertDialog; capture rules (modifier normalisation,
// conflict detection, saved binding shape) mirror
// common/widgets/keyboard_shortcuts/recording_dialog.dart so saved bindings
// still match the runtime matcher in src/keyboard/shortcuts.rs.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/recording_dialog.dart'
    show RecordingResult;
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_utils.dart';

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../settings/settings_native.dart' show MdNativeSettings;
import '../theme.dart';
import 'md_dialog.dart';

Future<RecordingResult?> showMdShortcutRecorder({
  required BuildContext context,
  required String actionId,
  required String actionLabel,
  required List<Map<String, dynamic>> existingBindings,
  required String Function(String) actionLabelLookup,
}) async {
  // macOS: a native sheet (on the settings window when it is open).
  final native = _NativeRecorder(actionId, existingBindings);
  RecordingResult? result;
  final shown = await MdSheet.show(
    build: () => native.state(actionLabel, actionLabelLookup),
    onEvent: (sheet, id, value) {
      switch (id) {
        case 'key':
          native.onKey(value);
          sheet.refresh();
        case 'cancel':
          result = null;
          sheet.close();
        case 'save':
          result = native.result();
          if (result != null) sheet.close();
      }
    },
  );
  if (shown) return result;
  if (!context.mounted) return null;
  return showMdDialog<RecordingResult>(
    context,
    barrierDismissible: false,
    builder: (_) => _Recorder(
      actionId: actionId,
      actionLabel: actionLabel,
      existingBindings: existingBindings,
      actionLabelLookup: actionLabelLookup,
    ),
  );
}

/// State of the native recorder sheet. Same rules as [_RecorderState]; key
/// events come from AppKit ({keyCode, chars, mods}).
class _NativeRecorder {
  _NativeRecorder(this.actionId, this.existingBindings);

  final String actionId;
  final List<Map<String, dynamic>> existingBindings;
  Set<String> _mods = {};
  String? _key;
  String? _unsupported;

  bool get _isMac =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;

  // macOS: Caps Lock, Shift, Ctrl, Option, Cmd, Fn (left/right).
  static const _macModifierCodes = {
    0x39,
    0x38,
    0x3C,
    0x3B,
    0x3E,
    0x3A,
    0x3D,
    0x37,
    0x36,
    0x3F
  };

  // Windows hardware scan codes for modifier/lock keys.
  static const _winModifierCodes = {
    0x2A,
    0x36,
    0x1D,
    0xE01D,
    0x38,
    0xE038,
    0xE05B,
    0xE05C,
    0x3A,
    0x45,
    0xE045,
    0x46,
  };

  void onKey(Object? value) {
    if (value is! Map) return;
    final raw = (value['mods'] as List?)?.cast<String>() ?? const [];
    final mods = {
      if (raw.contains('alt')) 'alt',
      if (raw.contains('shift')) 'shift',
      if (_isMac && raw.contains('cmd')) 'primary',
      if (_isMac && raw.contains('ctrl')) 'ctrl',
      if (!_isMac && raw.contains('ctrl')) 'primary',
    };
    final code = value['keyCode'];
    if (code is! int) {
      // Modifiers changed only: a live preview until a key completes the
      // chord; releasing them afterwards keeps what was pressed.
      if (_key == null) _mods = mods;
      return;
    }
    _mods = mods;
    if (!_isMac && value['altGr'] == true) {
      _key = null;
      _unsupported = 'AltGr';
      return;
    }
    final physical =
        _isMac ? kMacOsToPhysicalKey[code] : kWindowsToPhysicalKey[code];
    final name = physical == null ? null : physicalKeyName(physical);
    _key = name;
    _unsupported = null;
    final modCodes = _isMac ? _macModifierCodes : _winModifierCodes;
    if (name == null && !modCodes.contains(code)) {
      final chars = '${value['chars'] ?? ''}'.trim();
      _unsupported = chars.isNotEmpty ? chars.toUpperCase() : '#$code';
    }
  }

  String? get _conflictId {
    if (_key == null || _mods.isEmpty) return null;
    for (final b in existingBindings) {
      final other = b['action'] as String?;
      if (other == null || other == actionId) continue;
      final mods = shortcutModSetFrom(b['mods']);
      if (b['key'] == _key &&
          mods.length == _mods.length &&
          mods.containsAll(_mods)) {
        return other;
      }
    }
    return null;
  }

  RecordingResult? result() {
    if (_key == null || _mods.isEmpty) return null;
    return RecordingResult({
      'action': actionId,
      'mods': canonicalShortcutModsForSave(_mods),
      'key': _key!,
    }, _conflictId);
  }

  Map<String, Object?> state(
      String actionLabel, String Function(String) labelOf) {
    final conflict = _conflictId;
    final canSave = _key != null && _mods.isNotEmpty;
    final (String? symbol, String color, String text) = switch (true) {
      _ when _unsupported != null => (
          'exclamationmark.circle.fill',
          'error',
          tr('不支持按键 {0}', [_unsupported])
        ),
      _ when _key != null && _mods.isEmpty => (
          'exclamationmark.circle.fill',
          'error',
          tr('需要包含至少一个修饰键（{0}）',
              [_isMac ? '⌘ / ⌃ / ⌥ / ⇧' : 'Ctrl / Alt / Shift'])
        ),
      _ when conflict != null => (
          'exclamationmark.triangle.fill',
          'warn',
          tr('已被「{0}」使用，保存将替换', [labelOf(conflict)])
        ),
      _ when canSave => ('checkmark.circle.fill', 'ok', tr('可以使用')),
      _ => (null, 'muted', tr('按 Esc 取消')),
    };
    const macCaps = {'primary': '⌘', 'ctrl': '⌃', 'alt': '⌥', 'shift': '⇧'};
    const pcCaps = {'primary': 'Ctrl', 'alt': 'Alt', 'shift': 'Shift'};
    final caps = _isMac ? macCaps : pcCaps;
    return {
      if (MdNativeSettings.isOpen) 'parent': 'settings',
      'title': tr('设置快捷键'),
      'message': tr('为「{0}」按下新的组合键', [actionLabel]),
      'width': 400,
      'capture': true,
      'groups': [
        {
          'plain': true,
          'rows': [
            {
              't': 'capture',
              'caps': [
                for (final m in const ['ctrl', 'alt', 'shift', 'primary'])
                  if (_mods.contains(m)) caps[m],
                if (_key != null) _shortcutKeyCap(_key!),
              ],
              'empty': tr('请按下组合键…'),
              'status': text,
              if (symbol != null) 'symbol': symbol,
              'symbolColor': color,
            },
          ],
        },
      ],
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {
          'id': 'save',
          'label': conflict != null ? tr('替换') : tr('保存'),
          'primary': true,
          'enabled': canSave,
        },
      ],
    };
  }
}

String _shortcutKeyCap(String k) {
  const named = {
    'delete': 'Del',
    'backspace': '⌫',
    'enter': '↩',
    'tab': 'Tab',
    'space': 'Space',
    'arrow_left': '←',
    'arrow_right': '→',
    'arrow_up': '↑',
    'arrow_down': '↓',
    'home': 'Home',
    'end': 'End',
    'page_up': 'PgUp',
    'page_down': 'PgDn',
    'insert': 'Ins',
  };
  if (named.containsKey(k)) return named[k]!;
  if (k.startsWith('digit')) return k.substring(5);
  return k.toUpperCase();
}

class _Recorder extends StatefulWidget {
  final String actionId;
  final String actionLabel;
  final List<Map<String, dynamic>> existingBindings;
  final String Function(String) actionLabelLookup;
  const _Recorder({
    required this.actionId,
    required this.actionLabel,
    required this.existingBindings,
    required this.actionLabelLookup,
  });

  @override
  State<_Recorder> createState() => _RecorderState();
}

class _RecorderState extends State<_Recorder> {
  final _focus = FocusNode();
  Set<String> _mods = {};
  String? _key;
  String? _unsupported;

  static final _modifierKeys = <LogicalKeyboardKey>{
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.numLock,
    LogicalKeyboardKey.scrollLock,
    LogicalKeyboardKey.fn,
    LogicalKeyboardKey.fnLock,
  };

  bool get _isMac =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  String? get _conflictId {
    if (_key == null || _mods.isEmpty) return null;
    for (final b in widget.existingBindings) {
      final other = b['action'] as String?;
      if (other == null || other == widget.actionId) continue;
      final mods = shortcutModSetFrom(b['mods']);
      if (b['key'] == _key &&
          mods.length == _mods.length &&
          mods.containsAll(_mods)) {
        return other;
      }
    }
    return null;
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    if (e is! KeyDownEvent) return KeyEventResult.handled;
    final hw = HardwareKeyboard.instance;
    final mods = <String>{
      if (hw.isAltPressed) 'alt',
      if (hw.isShiftPressed) 'shift',
      if (_isMac && hw.isMetaPressed) 'primary',
      if (_isMac && hw.isControlPressed) 'ctrl',
      if (!_isMac && hw.isControlPressed) 'primary',
    };
    final name = shortcutKeyNameForEvent(e);
    setState(() {
      _mods = mods;
      if (!_isMac &&
          hw.logicalKeysPressed.contains(LogicalKeyboardKey.altGraph)) {
        _key = null;
        _unsupported = 'AltGr';
        return;
      }
      _key = name;
      _unsupported = null;
      if (name == null && !_modifierKeys.contains(e.logicalKey)) {
        final l = e.logicalKey;
        _unsupported =
            l.keyLabel.isNotEmpty ? l.keyLabel : (l.debugName ?? '?');
      }
    });
    return KeyEventResult.handled;
  }

  KeyEventResult _onRaw(FocusNode _, RawKeyEvent e) {
    final d = e.data;
    // GTK may report AltGr only through Mod5.
    if (e is RawKeyDownEvent &&
        d is RawKeyEventDataLinux &&
        d.keyHelper is GtkKeyHelper &&
        (d.modifiers & (1 << 7)) != 0) {
      setState(() {
        _key = null;
        _unsupported = 'AltGr';
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _save() {
    if (_key == null || _mods.isEmpty) return;
    Navigator.of(context).pop(RecordingResult({
      'action': widget.actionId,
      'mods': canonicalShortcutModsForSave(_mods),
      'key': _key!,
    }, _conflictId));
  }

  List<String> get _caps {
    const macCaps = {'primary': '⌘', 'ctrl': '⌃', 'alt': '⌥', 'shift': '⇧'};
    const pcCaps = {'primary': 'Ctrl', 'alt': 'Alt', 'shift': 'Shift'};
    return [
      for (final m in const ['ctrl', 'alt', 'shift', 'primary'])
        if (_mods.contains(m)) (_isMac ? macCaps : pcCaps)[m]!,
      if (_key != null) _keyCap(_key!),
    ];
  }

  String _keyCap(String k) => _shortcutKeyCap(k);

  @override
  Widget build(BuildContext context) {
    final conflict = _conflictId;
    final canSave = _key != null && _mods.isNotEmpty;
    final caps = _caps;

    final (IconData? icon, Color color, String text) = switch (true) {
      _ when _unsupported != null => (
          Icons.error_outline_rounded,
          const Color(0xFFE63E2A),
          tr('不支持按键 {0}', [_unsupported])
        ),
      _ when _key != null && _mods.isEmpty => (
          Icons.error_outline_rounded,
          const Color(0xFFE63E2A),
          tr('需要包含至少一个修饰键（{0}）',
              [_isMac ? '⌘ / ⌃ / ⌥ / ⇧' : 'Ctrl / Alt / Shift'])
        ),
      _ when conflict != null => (
          Icons.warning_amber_rounded,
          const Color(0xFFF57C2C),
          tr('已被「{0}」使用，保存将替换', [widget.actionLabelLookup(conflict)])
        ),
      _ when canSave => (
          Icons.check_circle_rounded,
          MdColors.online,
          tr('可以使用')
        ),
      _ => (null, MdColors.textTertiary, tr('按 Esc 取消')),
    };

    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      onKey: _onRaw,
      child: MdDialogFrame(
        title: tr('设置快捷键'),
        width: 400,
        // UU Windows QSS 168–170: editor shell R7, 1 px gray 117 at 115/255.
        winRadius: 7,
        winBorder: MdWin.shellBorder,
        actions: [
          MdButton(label: tr('取消'), onTap: () => Navigator.of(context).pop()),
          MdButton(
            label: conflict != null ? tr('替换') : tr('保存'),
            kind: MdButtonKind.primary,
            onTap: canSave ? _save : null,
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              tr('为「{0}」按下新的组合键', [widget.actionLabel]),
              style:
                  const TextStyle(fontSize: 13, color: MdColors.textSecondary),
            ),
            const SizedBox(height: 12),
            Container(
              height: 72,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.white.mdAlpha(0.7),
                // UU Windows capture card: R4, 1 px black 15/255.
                borderRadius: BorderRadius.circular(MdWin.on ? 4 : 10),
                border: Border.all(
                    color: caps.isEmpty
                        ? (MdWin.on ? MdWin.softBorder : MdColors.cardBorder)
                        : MdColors.accent,
                    width: caps.isEmpty ? 1 : 1.5),
              ),
              child: caps.isEmpty
                  ? Text(tr('请按下组合键…'),
                      style: const TextStyle(
                          fontSize: 14, color: MdColors.textTertiary))
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < caps.length; i++) ...[
                          if (i > 0) const SizedBox(width: 6),
                          _BigCap(caps[i]),
                        ],
                      ],
                    ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 18,
              child: Row(children: [
                if (icon != null) ...[
                  Icon(icon, size: 15, color: color),
                  const SizedBox(width: 5),
                ],
                Expanded(
                  child: Text(text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: color)),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }
}

class _BigCap extends StatelessWidget {
  final String cap;
  const _BigCap(this.cap);

  @override
  Widget build(BuildContext context) => Container(
        constraints: const BoxConstraints(minWidth: 34),
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: MdColors.accentSoft,
          borderRadius: BorderRadius.circular(7),
          border: Border(
              bottom:
                  BorderSide(color: MdColors.accent.mdAlpha(0.25), width: 2)),
        ),
        child: Text(cap,
            style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: MdColors.accent)),
      );
}
