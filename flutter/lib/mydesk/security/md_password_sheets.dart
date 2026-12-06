// macOS: the permanent password, unlock PIN and PIN check forms as native
// sheets (MdSheet → custom/macos/md_shell.swift), driven by the widget-free
// controllers in md_password_forms.dart. Each function returns null when
// native sheets are unavailable so the caller opens the Flutter dialog.
import 'package:flutter_hbb/common.dart' show translate;

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../settings/settings_native.dart' show MdNativeSettings;
import 'md_password_forms.dart';

/// [live]: every edit comes back as "_field" (rules update while typing);
/// [maxLength] caps the field natively.
Map<String, Object?> _secure(String id, String label, String value,
        {String placeholder = '', bool live = false, int? maxLength}) =>
    {
      't': 'field',
      'id': id,
      'label': label,
      'placeholder': placeholder,
      'value': value,
      'secure': true,
      if (live) 'live': true,
      if (maxLength != null && maxLength > 0) 'maxLength': maxLength,
      'rev': '0',
    };

Map<String, Object?> get _parent =>
    MdNativeSettings.isOpen ? {'parent': 'settings'} : const {};

/// 设置固定密码. True when a password was saved or removed.
Future<bool?> mdNativePermanentPassword() async {
  if (!MdSheet.available) return null;
  final form = MdPermanentPasswordForm();
  await form.loadStatus();
  var changed = false;
  String rules() => [
        for (final r in form.rules) '${r.satisfied ? '✓' : '·'} ${r.label}'
      ].join('   ');
  final shown = await MdSheet.show(
    listen: [form],
    waitForEventOnClose: true,
    build: () => {
      ..._parent,
      'title': translate('Set permanent password'),
      'width': 420,
      if (form.statusTip.isNotEmpty) 'message': form.statusTip,
      'groups': [
        {
          'footer': form.password.trim().isEmpty
              ? tr('需包含数字、大小写字母，至少 8 位')
              : '${rules()}   ${tr('强度')}：${form.strengthLabel}',
          'rows': [
            _secure(MdPermanentPasswordForm.fieldPassword,
                translate('Password'), form.password,
                live: true, maxLength: form.maxLength),
            _secure(MdPermanentPasswordForm.fieldConfirmation,
                translate('Confirmation'), form.confirmation,
                live: true, maxLength: form.maxLength),
          ],
        },
      ],
      if (form.error != null) 'error': form.error,
      'buttons': [
        if (form.localPasswordSet)
          {
            'id': 'remove',
            'label': translate('Remove'),
            'leading': true,
            'enabled': form.canRemove,
          },
        {
          'id': 'cancel',
          'label': tr('取消'),
          'cancel': true,
          'enabled': !form.busy,
        },
        {
          'id': 'save',
          'label': form.busy ? tr('正在保存…') : tr('保存'),
          'primary': true,
          'enabled': !form.busy,
        },
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      form.setField(MdPermanentPasswordForm.fieldPassword,
          mdSheetField(value, MdPermanentPasswordForm.fieldPassword));
      form.setField(MdPermanentPasswordForm.fieldConfirmation,
          mdSheetField(value, MdPermanentPasswordForm.fieldConfirmation));
      if (id == '_field') return;
      final ok = id == 'remove'
          ? await form.remove()
          : id == 'save' && form.canSubmit && await form.submit();
      if (ok) {
        changed = true;
        return sheet.close();
      }
      sheet.refresh();
    },
  );
  form.dispose();
  return shown ? changed : null;
}

/// 设置 / 修改解锁 PIN (two empty fields clear it).
Future<bool?> mdNativeUnlockPin() async {
  if (!MdSheet.available) return null;
  final form = MdUnlockPinForm();
  var changed = false;
  final shown = await MdSheet.show(
    listen: [form],
    waitForEventOnClose: true,
    build: () => {
      ..._parent,
      'title': form.hasExistingPin ? tr('修改 PIN') : tr('设置 PIN'),
      'width': 400,
      'message': tr('设置解锁 PIN，防止他人修改安全和网络设置。'),
      'groups': [
        {
          'footer': tr('至少 4 位。两栏都留空并保存可清除 PIN。'),
          'rows': [
            _secure(MdUnlockPinForm.fieldPin, 'PIN', form.pin,
                live: true, maxLength: form.maxLength),
            _secure(MdUnlockPinForm.fieldConfirmation,
                translate('Confirmation'), form.confirmation,
                live: true, maxLength: form.maxLength),
          ],
        },
      ],
      if (form.error != null) 'error': form.error,
      'buttons': [
        {
          'id': 'cancel',
          'label': tr('取消'),
          'cancel': true,
          'enabled': !form.busy,
        },
        {
          'id': 'save',
          'label': form.busy ? tr('正在保存…') : tr('保存'),
          'primary': true,
          'enabled': form.canSubmit,
        },
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      if (id != 'save' && id != '_field') return;
      form.setField(MdUnlockPinForm.fieldPin,
          mdSheetField(value, MdUnlockPinForm.fieldPin));
      form.setField(MdUnlockPinForm.fieldConfirmation,
          mdSheetField(value, MdUnlockPinForm.fieldConfirmation));
      if (id == '_field') return;
      if (await form.submit()) {
        changed = true;
        return sheet.close();
      }
      sheet.refresh();
    },
  );
  form.dispose();
  return shown ? changed : null;
}

/// 输入解锁 PIN. True when the PIN was right; null when the native sheet is
/// unavailable or there is no PIN to check (system authentication instead).
Future<bool?> mdNativeCheckPin(String pin,
    {bool parentSettings = true}) async {
  if (!MdSheet.available || pin.isEmpty) return null;
  final form = MdCheckPinForm(expectedPin: pin);
  if (!form.usesPin) {
    form.dispose();
    return null;
  }
  var passed = false;
  final shown = await MdSheet.show(
    listen: [form],
    build: () => {
      if (parentSettings) ..._parent,
      'title': tr('输入解锁 PIN'),
      'width': 360,
      'groups': [
        {
          'rows': [_secure(MdCheckPinForm.fieldPin, 'PIN', form.pin)],
        },
      ],
      if (form.error != null) 'error': form.error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {
          'id': 'ok',
          'label': tr('解锁'),
          'primary': true,
          'enabled': form.canSubmit,
        },
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      if (id != 'ok') return;
      form.setField(
          MdCheckPinForm.fieldPin, mdSheetField(value, MdCheckPinForm.fieldPin));
      if (await form.submit()) {
        passed = true;
        return sheet.close();
      }
      sheet.refresh();
    },
  );
  form.dispose();
  return shown ? passed : null;
}
