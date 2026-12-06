import 'dart:async';

import 'package:flutter_hbb/mydesk/security/md_password_forms_core.dart';
import 'package:flutter_test/flutter_test.dart';

String _idTranslate(String key) => key;

String _mappedTranslate(String key) => const <String, String>{
      'Prompt': '提示',
      'Failed': '失败',
      'digit': '数字',
      'uppercase': '大写字母',
      'lowercase': '小写字母',
      'length>=8': '长度不小于 8',
      'The confirmation is not identical.': '两次输入不匹配',
      'password-hidden-tip': '永久密码已设置（已隐藏）',
      'preset-password-in-use-tip': '当前使用预设密码',
      'Wrong PIN': 'PIN 码错误',
      'Requires at least {4} characters': '不少于4个字符',
      'Weak': '弱',
      'Medium': '中',
      'Strong': '强',
    }[key] ??
    key;

Future<String> _emptyCommon(String _) async => '';
Future<bool> _denySystemAuth() async => false;

void main() {
  group('MdPermanentPasswordFormCore', () {
    test('canSubmit mirrors upstream non-empty check on trimmed fields', () {
      final form = MdPermanentPasswordFormCore(
        savePassword: (_) async => true,
        getCommon: _emptyCommon,
        translate: _idTranslate,
      );
      addTearDown(form.dispose);

      expect(form.canSubmit, isFalse);
      expect(form.maxLength, kMdDefaultMaxEncryptLen);

      form.setField(MdPermanentPasswordFormCore.fieldPassword, '   ');
      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, '\t ');
      expect(form.canSubmit, isFalse);

      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, 'x');
      expect(form.canSubmit, isTrue);

      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, '');
      expect(form.canSubmit, isFalse);

      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'a');
      expect(form.canSubmit, isTrue);
    });

    test('validates all 4 password rules in exact upstream order', () async {
      final saved = <String>[];
      final form = MdPermanentPasswordFormCore(
        savePassword: (p) async {
          saved.add(p);
          return true;
        },
        getCommon: _emptyCommon,
        translate: _mappedTranslate,
      );
      addTearDown(form.dispose);

      form.setField(MdPermanentPasswordFormCore.fieldPassword, '---');
      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, 'mismatch');

      // Rules are checked before confirmation match.
      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 数字, 大写字母, 小写字母, 长度不小于 8');
      expect(form.confirmationError, isNull);
      expect(form.error, form.passwordError);
      expect(saved, isEmpty);

      // Missing digit only.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Abcdefgh');
      expect(form.passwordError, isNull);
      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 数字');

      // Missing uppercase only.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'abcdefg1');
      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 大写字母');

      // Missing lowercase only (non-cased CJK does not satisfy lowercase).
      form.setField(MdPermanentPasswordFormCore.fieldPassword, '密码密码密码1A');
      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 小写字母');

      // Too short (7 chars).
      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Abcdef1');
      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 长度不小于 8');

      // Non-ASCII cased letter satisfies uppercase rule.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Äbcdefg1');
      expect(form.rules.every((r) => r.satisfied), isTrue);
      expect(form.strength, isNot(MdPasswordStrength.empty));
      expect(form.strengthLabel, isNotEmpty);
    });

    test('checks confirmation match and trims password before saving',
        () async {
      final saved = <String>[];
      var notEmptyCalls = 0;
      final form = MdPermanentPasswordFormCore(
        savePassword: (p) async {
          saved.add(p);
          return true;
        },
        getCommon: _emptyCommon,
        translate: _mappedTranslate,
        onNotEmptySaved: () => notEmptyCalls++,
      );
      addTearDown(form.dispose);

      // Whitespace password + non-empty confirmation skips password rules and
      // fails on confirmation mismatch, matching desktop_home_page.dart:954-970.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, '   ');
      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, 'secret');
      expect(await form.submit(), isFalse);
      expect(form.passwordError, isNull);
      expect(form.confirmationError, '提示: 两次输入不匹配');
      expect(form.error, '提示: 两次输入不匹配');

      // Editing password does not clear confirmationError; editing confirmation does.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, '  Abcdef12  ');
      expect(form.confirmationError, '提示: 两次输入不匹配');
      form.setField(
          MdPermanentPasswordFormCore.fieldConfirmation, '  Abcdef12 ');
      expect(form.confirmationError, isNull);

      expect(await form.submit(), isTrue);
      expect(saved, ['Abcdef12']);
      expect(notEmptyCalls, 1);
      expect(form.localPasswordSet, isTrue);
      expect(form.permanentPasswordSet, isTrue);
      expect(form.error, isNull);
    });

    test('reports backend failure with upstream Prompt: Failed text', () async {
      var notEmptyCalls = 0;
      final form = MdPermanentPasswordFormCore(
        savePassword: (_) async => false,
        getCommon: _emptyCommon,
        translate: _mappedTranslate,
        onNotEmptySaved: () => notEmptyCalls++,
      );
      addTearDown(form.dispose);

      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Abcdef12');
      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, 'Abcdef12');

      expect(await form.submit(), isFalse);
      expect(form.passwordError, '提示: 失败');
      expect(form.confirmationError, isNull);
      expect(notEmptyCalls, 0);
    });

    test('loads status tips and supports removing local permanent password',
        () async {
      final commonValues = <String, String>{
        'local-permanent-password-set': 'false',
        'permanent-password-set': 'true',
      };
      final saved = <String>[];
      var notEmptyCalls = 0;
      var saveResult = true;

      final form = MdPermanentPasswordFormCore(
        getCommon: (key) async => commonValues[key] ?? '',
        savePassword: (p) async {
          saved.add(p);
          return saveResult;
        },
        translate: _mappedTranslate,
        onNotEmptySaved: () => notEmptyCalls++,
      );
      addTearDown(form.dispose);

      expect(form.statusTip, '');
      expect(form.canRemove, isFalse);

      await form.loadStatus();
      expect(form.statusLoaded, isTrue);
      expect(form.localPasswordSet, isFalse);
      expect(form.presetPassword, isTrue);
      expect(form.canRemove, isFalse);
      expect(form.statusTip, '当前使用预设密码');
      expect(await form.remove(), isFalse);
      expect(saved, isEmpty);

      commonValues['local-permanent-password-set'] = 'true';
      await form.loadStatus();
      expect(form.localPasswordSet, isTrue);
      expect(form.presetPassword, isFalse);
      expect(form.canRemove, isTrue);
      expect(form.statusTip, '永久密码已设置（已隐藏）');

      saveResult = false;
      expect(await form.remove(), isFalse);
      expect(saved, ['']);
      expect(form.passwordError, '提示: 失败');
      expect(form.localPasswordSet, isTrue);

      saveResult = true;
      expect(await form.remove(), isTrue);
      expect(saved, ['', '']);
      expect(form.localPasswordSet, isFalse);
      expect(form.presetPassword, isFalse);
      expect(form.canRemove, isFalse);
      expect(form.statusTip, '');
      expect(notEmptyCalls, 0);
    });

    test(
        'tracks busy state, blocks concurrent submits, and never notifies after dispose',
        () async {
      final completer = Completer<bool>();
      var saveCalls = 0;
      var notEmptyCalls = 0;
      final form = MdPermanentPasswordFormCore(
        savePassword: (_) {
          saveCalls++;
          return completer.future;
        },
        getCommon: _emptyCommon,
        translate: _idTranslate,
        onNotEmptySaved: () => notEmptyCalls++,
      );

      var notifications = 0;
      form.addListener(() => notifications++);

      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Abcdef12');
      form.setField(MdPermanentPasswordFormCore.fieldConfirmation, 'Abcdef12');

      final pending = form.submit();
      expect(form.busy, isTrue);
      expect(form.canSubmit, isFalse);
      // Concurrent submit is ignored while busy.
      expect(await form.submit(), isFalse);
      expect(saveCalls, 1);

      final beforeDispose = notifications;
      form.dispose();
      completer.complete(true);
      expect(await pending, isFalse);
      expect(notifications, beforeDispose);
      expect(notEmptyCalls, 0);

      // Post-dispose mutations and submits are silent no-ops.
      form.setField(MdPermanentPasswordFormCore.fieldPassword, 'Other123');
      expect(await form.submit(), isFalse);
      expect(notifications, beforeDispose);
    });

    test('loadStatus after dispose does not notify listeners', () async {
      final completer = Completer<String>();
      final form = MdPermanentPasswordFormCore(
        savePassword: (_) async => true,
        getCommon: (_) => completer.future,
        translate: _idTranslate,
      );
      var notifications = 0;
      form.addListener(() => notifications++);

      final pending = form.loadStatus();
      form.dispose();
      completer.complete('true');
      await pending;
      expect(notifications, 0);
      expect(form.statusLoaded, isFalse);
    });

    test('throws ArgumentError on unknown field names', () {
      final form = MdPermanentPasswordFormCore(
        savePassword: (_) async => true,
        getCommon: _emptyCommon,
        translate: _idTranslate,
      );
      addTearDown(form.dispose);

      expect(() => form.field('unknown'), throwsArgumentError);
      expect(() => form.fieldError('unknown'), throwsArgumentError);
      expect(() => form.setField('unknown', 'v'), throwsArgumentError);
    });
  });

  group('MdUnlockPinFormCore', () {
    test('initializes both fields from initialPin and validates confirmation',
        () async {
      final saved = <String>[];
      final form = MdUnlockPinFormCore(
        initialPin: '1234',
        savePin: (pin) {
          saved.add(pin);
          return '';
        },
        translate: _mappedTranslate,
      );
      addTearDown(form.dispose);

      expect(form.pin, '1234');
      expect(form.confirmation, '1234');
      expect(form.hasExistingPin, isTrue);
      expect(form.canClear, isTrue);
      expect(form.canSubmit, isTrue);

      form.setField(MdUnlockPinFormCore.fieldConfirmation, '5678');
      expect(await form.submit(), isFalse);
      // No "Prompt: " prefix in changeUnlockPinDialog (dialog.dart:2725).
      expect(form.confirmationError, '两次输入不匹配');
      expect(form.pinError, isNull);
      expect(form.error, '两次输入不匹配');
      expect(saved, isEmpty);
    });

    test(
        'enforces Rust min/max Unicode character length rules and saves trimmed PIN',
        () async {
      final saved = <String>[];
      var onSavedCalls = 0;
      final form = MdUnlockPinFormCore(
        initialPin: '',
        maxLength: 6,
        savePin: (pin) {
          saved.add(pin);
          return '';
        },
        translate: _mappedTranslate,
        onSaved: () => onSavedCalls++,
      );
      addTearDown(form.dispose);

      expect(form.hasExistingPin, isFalse);
      expect(form.canClear, isFalse);

      // Too short after trimming (3 chars).
      form.setField(MdUnlockPinFormCore.fieldPin, ' 123 ');
      form.setField(MdUnlockPinFormCore.fieldConfirmation, '123');
      expect(await form.submit(), isFalse);
      expect(form.pinError, '不少于4个字符');
      expect(saved, isEmpty);

      // Too long (> maxLength 6).
      form.setField(MdUnlockPinFormCore.fieldPin, '1234567');
      form.setField(MdUnlockPinFormCore.fieldConfirmation, '1234567');
      expect(await form.submit(), isFalse);
      expect(form.pinError, 'No more than 6 characters');
      expect(saved, isEmpty);

      // Multi-byte Unicode runes counted by scalar values (4 runes == minPinLength).
      form.setField(MdUnlockPinFormCore.fieldPin, '  🔑🔐🔒🔓  ');
      form.setField(MdUnlockPinFormCore.fieldConfirmation, '🔑🔐🔒🔓');
      expect(await form.submit(), isTrue);
      expect(saved, ['🔑🔐🔒🔓']);
      expect(onSavedCalls, 1);
      expect(form.hasExistingPin, isTrue);
      expect(form.canClear, isTrue);
      expect(form.error, isNull);
    });

    test(
        'supports clearing PIN via empty submit or clear() and surfaces backend errors',
        () async {
      final saved = <String>[];
      var backendErr = '';
      var onSavedCalls = 0;
      final form = MdUnlockPinFormCore(
        initialPin: '2468',
        savePin: (pin) {
          saved.add(pin);
          return backendErr;
        },
        translate: _mappedTranslate,
        onSaved: () => onSavedCalls++,
      );
      addTearDown(form.dispose);

      // Submitting empty fields clears the PIN (bypasses min length).
      form.setField(MdUnlockPinFormCore.fieldPin, '  ');
      form.setField(MdUnlockPinFormCore.fieldConfirmation, '');
      expect(await form.submit(), isTrue);
      expect(saved, ['']);
      expect(form.hasExistingPin, isFalse);
      expect(onSavedCalls, 1);

      // Set a PIN back, then test backend error on save.
      backendErr = 'IPC error';
      form.setField(MdUnlockPinFormCore.fieldPin, '9999');
      form.setField(MdUnlockPinFormCore.fieldConfirmation, '9999');
      expect(await form.submit(), isFalse);
      expect(form.pinError, 'IPC error');
      expect(onSavedCalls, 1);

      // Succeed and then test clear().
      backendErr = '';
      expect(await form.submit(), isTrue);
      expect(form.hasExistingPin, isTrue);
      expect(onSavedCalls, 2);

      expect(await form.clear(), isTrue);
      expect(form.pin, '');
      expect(form.confirmation, '');
      expect(form.hasExistingPin, isFalse);
      expect(saved.last, '');
      expect(onSavedCalls, 3);
    });

    test('handles async savePin busy flag and dispose without notifying',
        () async {
      final completer = Completer<String>();
      var saveCalls = 0;
      var savedCallbackCount = 0;
      final form = MdUnlockPinFormCore(
        initialPin: '1234',
        savePin: (_) {
          saveCalls++;
          return completer.future;
        },
        translate: _idTranslate,
        onSaved: () => savedCallbackCount++,
      );

      var notifications = 0;
      form.addListener(() => notifications++);

      final pending = form.submit();
      expect(form.busy, isTrue);
      expect(form.canSubmit, isFalse);
      expect(form.canClear, isFalse);
      expect(await form.submit(), isFalse);
      expect(saveCalls, 1);

      final beforeDispose = notifications;
      form.dispose();
      completer.complete('');
      expect(await pending, isFalse);
      expect(notifications, beforeDispose);
      expect(savedCallbackCount, 0);
    });
  });

  group('MdCheckPinFormCore', () {
    test(
        'verifies PIN with trimming, tracks failed attempts, and never locks out',
        () async {
      var passedCalls = 0;
      final form = MdCheckPinFormCore(
        expectedPin: '1357',
        canUseSystemAuth: true,
        verifySystemAuth: _denySystemAuth,
        translate: _mappedTranslate,
        onPassed: () => passedCalls++,
      );
      addTearDown(form.dispose);

      expect(form.authMode, MdUnlockAuthMode.pin);
      expect(form.usesPin, isTrue);
      expect(form.usesSystemAuth, isFalse);
      expect(form.canSubmit, isTrue);

      // Empty submission fails with Wrong PIN.
      expect(await form.submit(), isFalse);
      expect(form.error, 'PIN 码错误');
      expect(form.failedAttempts, 1);
      expect(form.canSubmit, isTrue);

      // Repeated wrong attempts still stay submittable (matches upstream).
      form.setField(MdCheckPinFormCore.fieldPin, '0000');
      expect(form.error, isNull);
      expect(await form.submit(), isFalse);
      expect(form.error, 'PIN 码错误');
      expect(form.failedAttempts, 2);
      expect(form.passed, isFalse);
      expect(passedCalls, 0);

      // Correct PIN with leading/trailing spaces succeeds and resets failures.
      form.setField(MdCheckPinFormCore.fieldPin, '  1357  ');
      expect(await form.submit(), isTrue);
      expect(form.error, isNull);
      expect(form.failedAttempts, 0);
      expect(form.passed, isTrue);
      expect(passedCalls, 1);
    });

    test('falls back to system password auth when PIN is empty or disabled',
        () async {
      var systemAuthResult = false;
      var systemAuthCalls = 0;
      var passedCalls = 0;

      final form = MdCheckPinFormCore(
        expectedPin: '1357',
        unlockPinDisabled: true,
        canUseSystemAuth: true,
        verifySystemAuth: () async {
          systemAuthCalls++;
          return systemAuthResult;
        },
        translate: _mappedTranslate,
        onPassed: () => passedCalls++,
      );
      addTearDown(form.dispose);

      expect(form.authMode, MdUnlockAuthMode.systemAuth);
      expect(form.usesSystemAuth, isTrue);
      expect(form.usesPin, isFalse);
      expect(form.canSubmit, isTrue);

      expect(await form.submit(), isFalse);
      expect(systemAuthCalls, 1);
      expect(form.error, isNull);
      expect(form.failedAttempts, 1);
      expect(form.passed, isFalse);
      expect(passedCalls, 0);

      systemAuthResult = true;
      expect(await form.submit(), isTrue);
      expect(systemAuthCalls, 2);
      expect(form.failedAttempts, 0);
      expect(form.passed, isTrue);
      expect(passedCalls, 1);
    });

    test('reports unavailable when neither PIN nor system auth is usable',
        () async {
      final form = MdCheckPinFormCore(
        expectedPin: '',
        canUseSystemAuth: false,
        verifySystemAuth: _denySystemAuth,
        translate: _idTranslate,
      );
      addTearDown(form.dispose);

      expect(form.authMode, MdUnlockAuthMode.unavailable);
      expect(form.available, isFalse);
      expect(form.canSubmit, isFalse);
      expect(await form.submit(), isFalse);
    });

    test('handles busy and dispose safely for async verifyPin and systemAuth',
        () async {
      final pinCompleter = Completer<bool>();
      var passedCalls = 0;
      final pinForm = MdCheckPinFormCore(
        verifyPin: (_) => pinCompleter.future,
        verifySystemAuth: _denySystemAuth,
        canUseSystemAuth: true,
        translate: _idTranslate,
        onPassed: () => passedCalls++,
      );
      var pinNotifications = 0;
      pinForm.addListener(() => pinNotifications++);

      pinForm.setField(MdCheckPinFormCore.fieldPin, '2468');
      final pendingPin = pinForm.submit();
      expect(pinForm.busy, isTrue);
      expect(pinForm.canSubmit, isFalse);
      expect(await pinForm.submit(), isFalse);

      final beforePinDispose = pinNotifications;
      pinForm.dispose();
      pinCompleter.complete(true);
      expect(await pendingPin, isFalse);
      expect(pinNotifications, beforePinDispose);
      expect(passedCalls, 0);

      final sysCompleter = Completer<bool>();
      final sysForm = MdCheckPinFormCore(
        expectedPin: '',
        canUseSystemAuth: true,
        verifySystemAuth: () => sysCompleter.future,
        translate: _idTranslate,
        onPassed: () => passedCalls++,
      );
      var sysNotifications = 0;
      sysForm.addListener(() => sysNotifications++);

      final pendingSys = sysForm.submit();
      expect(sysForm.busy, isTrue);
      expect(sysForm.canSubmit, isFalse);
      expect(await sysForm.submit(), isFalse);

      final beforeSysDispose = sysNotifications;
      sysForm.dispose();
      sysCompleter.complete(true);
      expect(await pendingSys, isFalse);
      expect(sysNotifications, beforeSysDispose);
      expect(passedCalls, 0);
    });
  });
}
