import 'dart:async';

import 'package:back_button_interceptor/back_button_interceptor.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show BuildContext;
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart'
    show checkUnlockPinDialog;
import 'package:flutter_hbb/models/platform_model.dart';

import '../native/md_shell.dart' show MdShellRouteObserver;
import 'md_password_forms.dart' show MdCheckPinForm;
import 'md_password_sheets.dart';

class MdAppLock extends ChangeNotifier {
  MdAppLock._();

  static final MdAppLock instance = MdAppLock._();

  static const lockedKey = 'mydesk-app-locked';

  @visibleForTesting
  bool? isDesktopOverride;

  @visibleForTesting
  bool? isWebOverride;

  @visibleForTesting
  bool? canUseSystemAuthOverride;

  bool _loaded = false;
  bool _locked = false;
  bool _unlocking = false;

  bool get _isDesktop => isDesktopOverride ?? isDesktop;
  bool get _isWeb => isWebOverride ?? isWeb;
  bool get _canUseSystemAuth =>
      canUseSystemAuthOverride ?? (_isDesktop && !_isWeb);

  String _unlockPin() {
    if (!_isDesktop || _isWeb || isUnlockPinDisabled()) return '';
    try {
      return bind.mainGetUnlockPin();
    } catch (_) {
      return '';
    }
  }

  void _ensureLoaded() {
    if (_loaded) return;
    _readFromStorage();
  }

  void _readFromStorage() {
    _loaded = true;
    _locked = bind.mainGetLocalOption(key: lockedKey) == 'Y';
  }

  void reload() {
    _readFromStorage();
    notifyListeners();
  }

  bool get available => _unlockPin().isNotEmpty || _canUseSystemAuth;
  bool get usesPin => _unlockPin().isNotEmpty;

  bool get locked {
    _ensureLoaded();
    return available && _locked;
  }

  void lock() {
    _ensureLoaded();
    if (!available || _locked) return;
    _locked = true;
    unawaited(bind.mainSetLocalOption(key: lockedKey, value: 'Y'));
    notifyListeners();
  }

  Future<bool> unlock(BuildContext ctx,
      {String? enteredPin, ValueChanged<String>? onPinError}) async {
    _ensureLoaded();
    if (!locked) return true;
    if (!ctx.mounted || _unlocking) return false;
    _unlocking = true;
    try {
      final pin = _unlockPin();
      var accepted = false;
      if (pin.isNotEmpty && enteredPin != null) {
        final form = MdCheckPinForm(expectedPin: pin);
        try {
          form.setField(MdCheckPinForm.fieldPin, enteredPin);
          accepted = await form.submit();
          if (form.error case final String error) onPinError?.call(error);
        } finally {
          form.dispose();
        }
      } else if (pin.isNotEmpty) {
        final native = await mdNativeCheckPin(pin, parentSettings: false);
        if (native != null) {
          accepted = native;
        } else if (ctx.mounted) {
          // Over the native lock cover: mark the shell blocked so the
          // Flutter dialog gets the clicks.
          await MdShellRouteObserver.instance.withFormOverlay(
              () => _runDialog(ctx, () {
                    checkUnlockPinDialog(pin, () => accepted = true);
                  }));
        }
      } else if (_canUseSystemAuth) {
        accepted = await callMainCheckSuperUserPermission();
      }
      if (!accepted) return false;
      _locked = false;
      await bind.mainSetLocalOption(key: lockedKey, value: '');
      notifyListeners();
      return true;
    } finally {
      _unlocking = false;
    }
  }

  static final _dialogTag =
      RegExp(r'^BackButtonInterceptor: (\d+),', multiLine: true);

  Set<String> _openDialogTags() => _dialogTag
      .allMatches(BackButtonInterceptor.describe())
      .map((match) => match[1]!)
      .where(gFFI.dialogManager.existing)
      .toSet();

  Future<void> _runDialog(BuildContext context, void Function() open) async {
    final before = _openDialogTags();
    await Function.apply(open, const []);
    final diff = _openDialogTags().difference(before);
    final tag = diff.isEmpty ? null : diff.first;
    if (tag == null) return;
    while (context.mounted && gFFI.dialogManager.existing(tag)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!context.mounted && gFFI.dialogManager.existing(tag)) {
      gFFI.dialogManager.dismissByTag(tag);
    }
  }
}
