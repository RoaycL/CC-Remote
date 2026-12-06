// 设置 / 修改自定义验证码 (the permanent password) the way UU Remote asks
// for it: one input, the rule chips 8-16个字符 · 数字 · 字母 that light up
// as they are met, 取消 / 保存. macOS: a native sheet (MdSheet "chips" row,
// custom/macos/md_shell.swift); elsewhere a Flutter dialog after UU Windows
// (保存 and 取消 side by side under the field).
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../native/md_shell.dart' show MdShellRouteObserver;
import '../settings/settings_native.dart' show MdNativeSettings;
import '../theme.dart';
import '../widgets/md_dialog.dart';

/// UU's rules for the custom code.
class MdCustomCodeRules {
  static const int minLength = 8;
  static const int maxLength = 16;
  static final RegExp _digit = RegExp(r'[0-9]');
  static final RegExp _letter = RegExp(r'[A-Za-z]');
  static final RegExp _allowed = RegExp(r'^[0-9A-Za-z]*$');

  static bool lengthOk(String v) =>
      v.length >= minLength && v.length <= maxLength;
  static bool hasDigit(String v) => v.contains(_digit);
  static bool hasLetter(String v) => v.contains(_letter);
  static bool onlyAllowed(String v) => _allowed.hasMatch(v);
  static bool valid(String v) =>
      lengthOk(v) && hasDigit(v) && hasLetter(v) && onlyAllowed(v);

  /// (label, satisfied) in UU's order.
  static List<(String, bool)> chips(String v) => [
        (tr('{0}-{1}个字符', [minLength, maxLength]), lengthOk(v)),
        (tr('数字'), hasDigit(v)),
        (tr('字母'), hasLetter(v)),
      ];
}

Future<bool> _isSet() async =>
    await bind.mainGetCommon(key: 'permanent-password-set') == 'true';

Future<bool> _save(String code) =>
    bind.mainSetPermanentPasswordWithResult(password: code);

/// Opens the form; true once a new code was saved.
Future<bool> mdEditCustomCode(BuildContext context) async {
  final title = await _isSet() ? tr('修改自定义验证码') : tr('设置自定义验证码');
  if (MdSheet.available) {
    final native = await _native(title);
    if (native != null) return native;
  }
  if (!context.mounted) return false;
  final saved = await MdShellRouteObserver.instance.withFormOverlay(() async =>
      await showMdDialog<bool>(context,
          builder: (_) => _CustomCodeDialog(title: title)) ??
      false);
  return saved == true;
}

Future<bool?> _native(String title) async {
  var code = '';
  var busy = false;
  var saved = false;
  String? error;
  final shown = await MdSheet.show(
    waitForEventOnClose: true,
    build: () => {
      if (MdNativeSettings.isOpen) 'parent': 'settings',
      'title': title,
      'width': 400,
      'groups': [
        {
          'plain': true,
          'rows': [
            {
              't': 'field',
              'id': 'code',
              'label': '',
              'placeholder': tr('请输入自定义验证码'),
              'value': code,
              'live': true,
              'maxLength': MdCustomCodeRules.maxLength,
              'rev': '0',
            },
            {
              't': 'chips',
              'chips': [
                for (final (text, on) in MdCustomCodeRules.chips(code))
                  {'text': text, 'on': on},
              ],
            },
          ],
        },
      ],
      if (error != null) 'error': error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true, 'enabled': !busy},
        {
          'id': 'save',
          'label': tr('保存'),
          'primary': true,
          'enabled': !busy && MdCustomCodeRules.valid(code),
        },
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      code = mdSheetField(value, 'code').trim();
      error = MdCustomCodeRules.onlyAllowed(code) ? null : tr('只能包含数字和字母');
      if (id == '_field') return sheet.refresh();
      if (id != 'save' || busy || !MdCustomCodeRules.valid(code)) return;
      busy = true;
      sheet.refresh();
      final ok = await _save(code);
      busy = false;
      if (ok) {
        saved = true;
        return sheet.close();
      }
      error = tr('保存失败，请重试');
      sheet.refresh();
    },
  );
  return shown ? saved : null;
}

class _CustomCodeDialog extends StatefulWidget {
  final String title;
  const _CustomCodeDialog({required this.title});

  @override
  State<_CustomCodeDialog> createState() => _CustomCodeDialogState();
}

class _CustomCodeDialogState extends State<_CustomCodeDialog> {
  final _ctrl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() => _error = null));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  String get _code => _ctrl.text.trim();

  Future<void> _submit() async {
    if (_busy || !MdCustomCodeRules.valid(_code)) return;
    setState(() => _busy = true);
    final ok = await _save(_code);
    if (!mounted) return;
    if (ok) return Navigator.of(context).pop(true);
    setState(() {
      _busy = false;
      _error = tr('保存失败，请重试');
    });
  }

  @override
  Widget build(BuildContext context) {
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final canSave = !_busy && MdCustomCodeRules.valid(_code);
    final save = MdButton(
        label: tr('保存'),
        kind: MdButtonKind.primary,
        onTap: canSave ? _submit : null);
    final cancel = MdButton(
        label: tr('取消'),
        onTap: _busy ? null : () => Navigator.of(context).pop(false));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(false),
      },
      child: MdDialogFrame(
        title: widget.title,
        width: mac ? 400 : 446,
        actions: mac ? [cancel, save] : const [],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _ctrl,
              autofocus: true,
              maxLength: MdCustomCodeRules.maxLength,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Za-z]')),
              ],
              onSubmitted: (_) => _submit(),
              cursorColor: MdColors.accent,
              style: const TextStyle(fontSize: 14, color: MdColors.textPrimary),
              decoration: InputDecoration(
                isDense: true,
                counterText: '',
                hintText: tr('请输入自定义验证码'),
                hintStyle:
                    const TextStyle(fontSize: 14, color: MdColors.textTertiary),
                filled: true,
                fillColor: Colors.white,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                    borderSide: const BorderSide(color: Color(0x18000000))),
                focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                    borderSide: const BorderSide(color: Color(0xFF7DAAF0))),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final (text, on) in MdCustomCodeRules.chips(_code))
                _Chip(text, on),
            ]),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!,
                  style:
                      const TextStyle(fontSize: 12, color: Color(0xFFE63E2A))),
            ],
            if (!mac) ...[
              const SizedBox(height: 22),
              Row(children: [
                Expanded(child: save),
                const SizedBox(width: 8),
                Expanded(child: cancel),
              ]),
            ],
          ],
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  final String text;
  final bool on;
  const _Chip(this.text, this.on);

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: on ? const Color(0xFFDEEAFF) : const Color(0xFFF0F1F3),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 11,
                color: on ? MdColors.accent : const Color(0xFF9A9DA3))),
      );
}
