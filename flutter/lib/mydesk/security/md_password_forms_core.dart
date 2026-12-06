// Widget-free core controllers mirroring upstream password and unlock-PIN
// dialogs. Kept independent of `common.dart` / `platform_model.dart` so unit
// tests run without FFI or Flutter-3.24-only upstream imports; production
// `bind` / `translate` defaults live in `md_password_forms.dart`.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:password_strength/password_strength.dart'
    show estimatePasswordStrength;

typedef MdTranslateFn = String Function(String key);

/// Mirrors `libs/hbb_common/src/config/permanent_password.rs` `ENCRYPT_MAX_LEN`.
const int kMdDefaultMaxEncryptLen = 128;

/// Common lifecycle and field-state surface for password / PIN form controllers.
abstract class MdPasswordFormController extends ChangeNotifier {
  bool _busy = false;
  bool _disposed = false;

  bool get busy => _busy;
  bool get disposed => _disposed;

  /// First active error across the form (convenient for single-banner sheets).
  String? get error;

  /// Per-field error messages keyed by field name.
  Map<String, String?> get fieldErrors;

  /// Error for a specific field [name], or null when valid.
  String? fieldError(String name);

  /// Current raw value of field [name].
  String field(String name);

  /// Updates field [name] with [value]. Throws [ArgumentError] for unknown names.
  void setField(String name, String value);

  bool get canSubmit;

  Future<bool> submit();

  @protected
  void notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

enum MdPasswordRuleId { digit, uppercase, lowercase, minLength }

enum MdPasswordStrength { empty, weak, medium, strong }

class MdPasswordRuleStatus {
  const MdPasswordRuleStatus({
    required this.id,
    required this.label,
    required this.satisfied,
  });

  final MdPasswordRuleId id;
  final String label;
  final bool satisfied;
}

/// Core controller for setting or removing the permanent (fixed) password.
///
/// Mirrors `setPasswordDialog` in `flutter/lib/desktop/pages/desktop_home_page.dart`
/// and the validation rules in `flutter/lib/common/widgets/custom_password.dart`.
class MdPermanentPasswordFormCore extends MdPasswordFormController {
  static const String fieldPassword = 'password';
  static const String fieldConfirmation = 'confirmation';
  static const int minPasswordLength = 8;
  static const double _weakMediumThreshold = 0.33;
  static const double _mediumStrongThreshold = 0.67;

  static final RegExp _digitPattern = RegExp(r'[0-9]');

  MdPermanentPasswordFormCore({
    required Future<bool> Function(String password) savePassword,
    required Future<String> Function(String key) getCommon,
    int? maxLength,
    int Function()? getMaxLength,
    required MdTranslateFn translate,
    VoidCallback? onNotEmptySaved,
    bool localPasswordSet = false,
    bool permanentPasswordSet = false,
  })  : _savePassword = savePassword,
        _getCommon = getCommon,
        _maxLength = maxLength,
        _getMaxLength = getMaxLength ?? _fallbackMaxEncryptLen,
        _translate = translate,
        _onNotEmptySaved = onNotEmptySaved,
        _localPasswordSet = localPasswordSet,
        _permanentPasswordSet = permanentPasswordSet;

  static int _fallbackMaxEncryptLen() => kMdDefaultMaxEncryptLen;

  final Future<bool> Function(String password) _savePassword;
  final Future<String> Function(String key) _getCommon;
  int? _maxLength;
  final int Function() _getMaxLength;
  final MdTranslateFn _translate;
  final VoidCallback? _onNotEmptySaved;

  String _password = '';
  String _confirmation = '';
  String? _passwordError;
  String? _confirmationError;
  bool _localPasswordSet;
  bool _permanentPasswordSet;
  bool _statusLoaded = false;

  String get password => _password;
  String get confirmation => _confirmation;
  String? get passwordError => _passwordError;
  String? get confirmationError => _confirmationError;

  bool get localPasswordSet => _localPasswordSet;
  bool get permanentPasswordSet => _permanentPasswordSet;
  bool get presetPassword => _permanentPasswordSet && !_localPasswordSet;
  bool get statusLoaded => _statusLoaded;
  int get maxLength => _maxLength ??= _getMaxLength();

  /// Status hint matching `desktop_home_page.dart` (`password-hidden-tip` /
  /// `preset-password-in-use-tip`), or empty string when neither applies.
  String get statusTip {
    if (_localPasswordSet) {
      return _translate('password-hidden-tip');
    }
    if (presetPassword) {
      return _translate('preset-password-in-use-tip');
    }
    return '';
  }

  /// Evaluates the 4 upstream password rules in exact dialog order against
  /// `password.trim()`.
  List<MdPasswordRuleStatus> get rules {
    final pass = _password.trim();
    return <MdPasswordRuleStatus>[
      MdPasswordRuleStatus(
        id: MdPasswordRuleId.digit,
        label: _translate('digit'),
        satisfied: _hasDigit(pass),
      ),
      MdPasswordRuleStatus(
        id: MdPasswordRuleId.uppercase,
        label: _translate('uppercase'),
        satisfied: _hasUppercase(pass),
      ),
      MdPasswordRuleStatus(
        id: MdPasswordRuleId.lowercase,
        label: _translate('lowercase'),
        satisfied: _hasLowercase(pass),
      ),
      MdPasswordRuleStatus(
        id: MdPasswordRuleId.minLength,
        label: _translate('length>=$minPasswordLength'),
        satisfied: pass.length >= minPasswordLength,
      ),
    ];
  }

  /// Password strength level mirroring `PasswordStrengthIndicator`.
  MdPasswordStrength get strength {
    final pass = _password.trim();
    if (pass.isEmpty) return MdPasswordStrength.empty;
    final score = estimatePasswordStrength(pass);
    if (score < _weakMediumThreshold) return MdPasswordStrength.weak;
    if (score < _mediumStrongThreshold) return MdPasswordStrength.medium;
    return MdPasswordStrength.strong;
  }

  String get strengthLabel => switch (strength) {
        MdPasswordStrength.empty => '',
        MdPasswordStrength.weak => _translate('Weak'),
        MdPasswordStrength.medium => _translate('Medium'),
        MdPasswordStrength.strong => _translate('Strong'),
      };

  @override
  String? get error => _passwordError ?? _confirmationError;

  @override
  Map<String, String?> get fieldErrors => <String, String?>{
        fieldPassword: _passwordError,
        fieldConfirmation: _confirmationError,
      };

  @override
  String? fieldError(String name) => switch (name) {
        fieldPassword => _passwordError,
        fieldConfirmation => _confirmationError,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  String field(String name) => switch (name) {
        fieldPassword => _password,
        fieldConfirmation => _confirmation,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  void setField(String name, String value) {
    if (disposed) return;
    switch (name) {
      case fieldPassword:
        final changed = _password != value || _passwordError != null;
        _password = value;
        _passwordError = null;
        if (changed) notify();
      case fieldConfirmation:
        final changed = _confirmation != value || _confirmationError != null;
        _confirmation = value;
        _confirmationError = null;
        if (changed) notify();
      default:
        throw ArgumentError.value(name, 'name', 'Unknown field');
    }
  }

  @override
  bool get canSubmit =>
      !disposed &&
      !busy &&
      (_password.trim().isNotEmpty || _confirmation.trim().isNotEmpty);

  bool get canRemove => !disposed && !busy && _localPasswordSet;

  /// Loads `local-permanent-password-set` and `permanent-password-set`.
  Future<void> loadStatus() async {
    if (disposed) return;
    final local = (await _getCommon('local-permanent-password-set')) == 'true';
    if (disposed) return;
    final permanent = (await _getCommon('permanent-password-set')) == 'true';
    if (disposed) return;
    _localPasswordSet = local;
    _permanentPasswordSet = permanent;
    _statusLoaded = true;
    notify();
  }

  @override
  Future<bool> submit() async {
    if (!canSubmit) return false;
    _passwordError = null;
    _confirmationError = null;

    final pass = _password.trim();
    if (pass.isNotEmpty) {
      final violations = rules.where((r) => !r.satisfied).toList();
      if (violations.isNotEmpty) {
        _passwordError =
            '${_translate('Prompt')}: ${violations.map((r) => r.label).join(', ')}';
        notify();
        return false;
      }
    }
    if (_confirmation.trim() != pass) {
      _confirmationError =
          '${_translate('Prompt')}: ${_translate('The confirmation is not identical.')}';
      notify();
      return false;
    }

    _busy = true;
    notify();
    try {
      final ok = await _savePassword(pass);
      if (disposed) return false;
      if (!ok) {
        _passwordError = '${_translate('Prompt')}: ${_translate('Failed')}';
        return false;
      }
      _localPasswordSet = pass.isNotEmpty;
      if (pass.isNotEmpty) {
        _permanentPasswordSet = true;
        _onNotEmptySaved?.call();
      }
      return true;
    } finally {
      _busy = false;
      notify();
    }
  }

  /// Removes the local permanent password (mirrors the Remove button in
  /// `setPasswordDialog`, which calls `mainSetPermanentPasswordWithResult("")`).
  Future<bool> remove() async {
    if (!canRemove) return false;
    _passwordError = null;
    _confirmationError = null;
    _busy = true;
    notify();
    try {
      final ok = await _savePassword('');
      if (disposed) return false;
      if (!ok) {
        _passwordError = '${_translate('Prompt')}: ${_translate('Failed')}';
        return false;
      }
      _localPasswordSet = false;
      _permanentPasswordSet = false;
      return true;
    } finally {
      _busy = false;
      notify();
    }
  }

  static bool _hasDigit(String value) => value.contains(_digitPattern);

  static bool _hasUppercase(String value) => value.runes.any((int rune) {
        final character = String.fromCharCode(rune);
        return character.toUpperCase() == character &&
            character.toLowerCase() != character;
      });

  static bool _hasLowercase(String value) => value.runes.any((int rune) {
        final character = String.fromCharCode(rune);
        return character.toLowerCase() == character &&
            character.toUpperCase() != character;
      });
}

/// Core controller for setting, changing, or clearing the unlock PIN.
///
/// Mirrors `changeUnlockPinDialog` in `flutter/lib/common/widgets/dialog.dart`
/// and the PIN length rules in `src/ipc.rs` (`set_unlock_pin`).
class MdUnlockPinFormCore extends MdPasswordFormController {
  static const String fieldPin = 'pin';
  static const String fieldConfirmation = 'confirmation';
  static const int minPinLength = 4;

  MdUnlockPinFormCore({
    required String initialPin,
    required FutureOr<String> Function(String pin) savePin,
    int maxLength = kMdDefaultMaxEncryptLen,
    required MdTranslateFn translate,
    VoidCallback? onSaved,
  })  : _savePin = savePin,
        _translate = translate,
        _onSaved = onSaved,
        _maxLength = maxLength,
        _pin = initialPin,
        _confirmation = initialPin,
        _hasExistingPin = initialPin.trim().isNotEmpty;

  final FutureOr<String> Function(String pin) _savePin;
  final MdTranslateFn _translate;
  final VoidCallback? _onSaved;
  final int _maxLength;

  String _pin;
  String _confirmation;
  String? _pinError;
  String? _confirmationError;
  bool _hasExistingPin;

  String get pin => _pin;
  String get confirmation => _confirmation;
  String? get pinError => _pinError;
  String? get confirmationError => _confirmationError;
  bool get hasExistingPin => _hasExistingPin;
  int get maxLength => _maxLength;

  @override
  String? get error => _pinError ?? _confirmationError;

  @override
  Map<String, String?> get fieldErrors => <String, String?>{
        fieldPin: _pinError,
        fieldConfirmation: _confirmationError,
      };

  @override
  String? fieldError(String name) => switch (name) {
        fieldPin => _pinError,
        fieldConfirmation => _confirmationError,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  String field(String name) => switch (name) {
        fieldPin => _pin,
        fieldConfirmation => _confirmation,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  void setField(String name, String value) {
    if (disposed) return;
    switch (name) {
      case fieldPin:
        final changed = _pin != value || _pinError != null;
        _pin = value;
        _pinError = null;
        if (changed) notify();
      case fieldConfirmation:
        final changed = _confirmation != value || _confirmationError != null;
        _confirmation = value;
        _confirmationError = null;
        if (changed) notify();
      default:
        throw ArgumentError.value(name, 'name', 'Unknown field');
    }
  }

  /// Always enabled when not busy/disposed: submitting two empty fields clears
  /// the unlock PIN, matching upstream `changeUnlockPinDialog`.
  @override
  bool get canSubmit => !disposed && !busy;

  bool get canClear => !disposed && !busy && _hasExistingPin;

  @override
  Future<bool> submit() async {
    if (!canSubmit) return false;
    _pinError = null;
    _confirmationError = null;

    final pin = _pin.trim();
    final confirm = _confirmation.trim();
    if (pin != confirm) {
      _confirmationError = _translate('The confirmation is not identical.');
      notify();
      return false;
    }

    if (pin.isNotEmpty) {
      // Mirrors Rust `v.chars().count()` in `src/ipc.rs:2110`.
      final charCount = pin.runes.length;
      if (charCount < minPinLength) {
        _pinError =
            _translate('Requires at least {$minPinLength} characters');
        notify();
        return false;
      }
      if (charCount > _maxLength) {
        _pinError = _translate('No more than $_maxLength characters');
        notify();
        return false;
      }
    }

    _busy = true;
    notify();
    try {
      final errorMsg = await _savePin(pin);
      if (disposed) return false;
      if (errorMsg.isNotEmpty) {
        _pinError = _translate(errorMsg);
        return false;
      }
      _hasExistingPin = pin.isNotEmpty;
      _onSaved?.call();
      return true;
    } finally {
      _busy = false;
      notify();
    }
  }

  /// Clears both fields and submits an empty PIN to remove the unlock PIN.
  Future<bool> clear() {
    if (disposed || busy) return Future<bool>.value(false);
    _pin = '';
    _confirmation = '';
    return submit();
  }
}

enum MdUnlockAuthMode { pin, systemAuth, unavailable }

/// Core controller for verifying the unlock PIN (or falling back to OS
/// super-user authentication when no unlock PIN is active).
///
/// Mirrors `checkUnlockPinDialog` in `flutter/lib/common/widgets/dialog.dart`
/// and the unlock dispatch in `flutter/lib/mydesk/security/app_lock.dart`,
/// `flutter/lib/mydesk/settings/settings_model.dart`, and
/// `flutter/lib/desktop/pages/desktop_setting_page.dart`.
class MdCheckPinFormCore extends MdPasswordFormController {
  static const String fieldPin = 'pin';

  MdCheckPinFormCore({
    String expectedPin = '',
    bool unlockPinDisabled = false,
    FutureOr<bool> Function(String enteredPin)? verifyPin,
    required Future<bool> Function() verifySystemAuth,
    required bool canUseSystemAuth,
    required MdTranslateFn translate,
    VoidCallback? onPassed,
  })  : _expectedPin = unlockPinDisabled ? '' : expectedPin,
        _verifyPin = verifyPin,
        _verifySystemAuth = verifySystemAuth,
        _translate = translate,
        _onPassed = onPassed,
        _authMode = !unlockPinDisabled &&
                (verifyPin != null || expectedPin.isNotEmpty)
            ? MdUnlockAuthMode.pin
            : (canUseSystemAuth
                ? MdUnlockAuthMode.systemAuth
                : MdUnlockAuthMode.unavailable);

  final String _expectedPin;
  final MdUnlockAuthMode _authMode;
  final FutureOr<bool> Function(String enteredPin)? _verifyPin;
  final Future<bool> Function() _verifySystemAuth;
  final MdTranslateFn _translate;
  final VoidCallback? _onPassed;

  String _pin = '';
  String? _pinError;
  int _failedAttempts = 0;
  bool _passed = false;

  String get pin => _pin;
  String? get pinError => _pinError;
  MdUnlockAuthMode get authMode => _authMode;
  bool get usesPin => _authMode == MdUnlockAuthMode.pin;
  bool get usesSystemAuth => _authMode == MdUnlockAuthMode.systemAuth;
  bool get available => _authMode != MdUnlockAuthMode.unavailable;

  /// Number of consecutive failed verification attempts. Upstream imposes no
  /// lockout limit; retries stay enabled after failures.
  int get failedAttempts => _failedAttempts;
  bool get passed => _passed;

  @override
  String? get error => _pinError;

  @override
  Map<String, String?> get fieldErrors => <String, String?>{
        fieldPin: _pinError,
      };

  @override
  String? fieldError(String name) => switch (name) {
        fieldPin => _pinError,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  String field(String name) => switch (name) {
        fieldPin => _pin,
        _ => throw ArgumentError.value(name, 'name', 'Unknown field'),
      };

  @override
  void setField(String name, String value) {
    if (disposed) return;
    if (name != fieldPin) {
      throw ArgumentError.value(name, 'name', 'Unknown field');
    }
    final changed = _pin != value || _pinError != null;
    _pin = value;
    _pinError = null;
    if (changed) notify();
  }

  @override
  bool get canSubmit => !disposed && !busy && available;

  @override
  Future<bool> submit() async {
    if (!canSubmit) return false;
    _pinError = null;

    if (_authMode == MdUnlockAuthMode.pin) {
      final entered = _pin.trim();
      final verify = _verifyPin;
      if (verify == null) {
        final ok = entered == _expectedPin;
        if (!ok) {
          _failedAttempts++;
          _pinError = _translate('Wrong PIN');
          notify();
          return false;
        }
        _passed = true;
        _failedAttempts = 0;
        _onPassed?.call();
        notify();
        return true;
      }

      _busy = true;
      notify();
      try {
        final ok = await verify(entered);
        if (disposed) return false;
        if (!ok) {
          _failedAttempts++;
          _pinError = _translate('Wrong PIN');
          return false;
        }
        _passed = true;
        _failedAttempts = 0;
        _onPassed?.call();
        return true;
      } finally {
        _busy = false;
        notify();
      }
    }

    _busy = true;
    notify();
    try {
      final ok = await _verifySystemAuth();
      if (disposed) return false;
      if (!ok) {
        _failedAttempts++;
        return false;
      }
      _passed = true;
      _failedAttempts = 0;
      _onPassed?.call();
      return true;
    } finally {
      _busy = false;
      notify();
    }
  }
}
