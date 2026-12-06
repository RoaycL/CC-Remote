// Production-bound password / PIN form controllers wrapping the pure core
// controllers in `md_password_forms_core.dart` with upstream `bind` and
// `translate` defaults.
import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_hbb/common.dart' as upstream
    show
        callMainCheckSuperUserPermission,
        isDesktop,
        isUnlockPinDisabled,
        isWeb,
        translate;
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import 'md_password_forms_core.dart';

export 'md_password_forms_core.dart';

String _defaultTranslate(String key) => upstream.translate(key);
int _defaultMaxEncryptLen() => bind.mainMaxEncryptLen();
String _defaultGetUnlockPin() => bind.mainGetUnlockPin();
bool _defaultIsUnlockPinDisabled() => upstream.isUnlockPinDisabled();
Future<String> _defaultGetCommon(String key) => bind.mainGetCommon(key: key);
Future<bool> _defaultSavePermanentPassword(String password) =>
    bind.mainSetPermanentPasswordWithResult(password: password);
String _defaultSaveUnlockPin(String pin) => bind.mainSetUnlockPin(pin: pin);
Future<bool> _defaultCheckSystemAuth() =>
    upstream.callMainCheckSuperUserPermission();

/// Permanent (fixed) password form controller with upstream `bind` defaults.
class MdPermanentPasswordForm extends MdPermanentPasswordFormCore {
  static const String fieldPassword = MdPermanentPasswordFormCore.fieldPassword;
  static const String fieldConfirmation =
      MdPermanentPasswordFormCore.fieldConfirmation;
  static const int minPasswordLength =
      MdPermanentPasswordFormCore.minPasswordLength;

  MdPermanentPasswordForm({
    Future<bool> Function(String password)? savePassword,
    Future<String> Function(String key)? getCommon,
    int? maxLength,
    int Function()? getMaxLength,
    MdTranslateFn? translate,
    VoidCallback? onNotEmptySaved,
    bool localPasswordSet = false,
    bool permanentPasswordSet = false,
  }) : super(
          savePassword: savePassword ?? _defaultSavePermanentPassword,
          getCommon: getCommon ?? _defaultGetCommon,
          maxLength: maxLength,
          getMaxLength: getMaxLength ??
              (savePassword == null
                  ? _defaultMaxEncryptLen
                  : _fallbackMaxEncryptLen),
          translate: translate ?? _defaultTranslate,
          onNotEmptySaved: onNotEmptySaved,
          localPasswordSet: localPasswordSet,
          permanentPasswordSet: permanentPasswordSet,
        );

  static int _fallbackMaxEncryptLen() => kMdDefaultMaxEncryptLen;
}

/// Unlock-PIN set / change / clear form controller with upstream `bind` defaults.
class MdUnlockPinForm extends MdUnlockPinFormCore {
  static const String fieldPin = MdUnlockPinFormCore.fieldPin;
  static const String fieldConfirmation = MdUnlockPinFormCore.fieldConfirmation;
  static const int minPinLength = MdUnlockPinFormCore.minPinLength;

  MdUnlockPinForm({
    String? initialPin,
    String Function()? getUnlockPin,
    FutureOr<String> Function(String pin)? savePin,
    int? maxLength,
    int Function()? getMaxLength,
    MdTranslateFn? translate,
    VoidCallback? onSaved,
  }) : super(
          initialPin: initialPin ?? (getUnlockPin ?? _defaultGetUnlockPin)(),
          savePin: savePin ?? _defaultSaveUnlockPin,
          maxLength: maxLength ??
              (getMaxLength != null
                  ? getMaxLength()
                  : (savePin == null
                      ? _defaultMaxEncryptLen()
                      : kMdDefaultMaxEncryptLen)),
          translate: translate ?? _defaultTranslate,
          onSaved: onSaved,
        );
}

/// Unlock-PIN verification (and system-password fallback) controller with
/// upstream `bind` defaults.
class MdCheckPinForm extends MdCheckPinFormCore {
  static const String fieldPin = MdCheckPinFormCore.fieldPin;

  factory MdCheckPinForm({
    String? expectedPin,
    String Function()? getUnlockPin,
    bool Function()? isUnlockPinDisabled,
    FutureOr<bool> Function(String enteredPin)? verifyPin,
    Future<bool> Function()? verifySystemAuth,
    bool? canUseSystemAuth,
    MdTranslateFn? translate,
    VoidCallback? onPassed,
  }) {
    final disabled = isUnlockPinDisabled != null
        ? isUnlockPinDisabled()
        : (expectedPin == null && verifyPin == null
            ? _defaultIsUnlockPinDisabled()
            : false);
    final resolvedPin = disabled
        ? ''
        : (expectedPin ??
            (verifyPin != null
                ? ''
                : (getUnlockPin ?? _defaultGetUnlockPin)()));
    return MdCheckPinForm._(
      expectedPin: resolvedPin,
      unlockPinDisabled: disabled,
      verifyPin: verifyPin,
      verifySystemAuth: verifySystemAuth ?? _defaultCheckSystemAuth,
      canUseSystemAuth:
          canUseSystemAuth ?? (upstream.isDesktop && !upstream.isWeb),
      translate: translate ?? _defaultTranslate,
      onPassed: onPassed,
    );
  }

  MdCheckPinForm._({
    required super.expectedPin,
    required super.unlockPinDisabled,
    super.verifyPin,
    required super.verifySystemAuth,
    required super.canUseSystemAuth,
    required super.translate,
    super.onPassed,
  });
}
