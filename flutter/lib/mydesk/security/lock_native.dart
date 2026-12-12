// macOS: the 安全锁定 cover as a native full-window page (kind "lock",
// MdLockPage in custom/macos/md_shell.swift). Same texts and behaviour as
// widgets/lock_view.dart, which stays the fallback.
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart' show BuildContext;
import 'package:flutter/foundation.dart';

import '../brand.dart';
import '../i18n/i18n.dart';
import 'app_lock.dart';

class MdLockNative extends ChangeNotifier {
  MdLockNative._();
  static final instance = MdLockNative._();

  /// Only the macOS shell draws the lock page (WinUI does not yet).
  static bool get supported => Platform.isMacOS;

  /// The native lock page is (to be) on screen instead of MdLockView.
  static bool get showing => supported && MdAppLock.instance.locked;

  bool _busy = false;
  bool _failed = false;
  String? _pinError;

  String? get pinError => _failed ? _pinError : null;
  String get _failureReason => pinError ?? tr('解锁未成功，请重试');

  String? get pinLabel => MdAppLock.instance.usesPin ? tr('输入解锁 PIN') : null;

  Map<String, Object?> state({bool inlinePin = false}) => {
        'kind': 'lock',
        'symbol': 'lock.fill',
        'title': tr('已安全锁定'),
        'desc': tr('{0} 已锁定，解锁前无法在本机操作。远程连接服务仍在运行，不影响他人连接本机。',
            [mdAppName]),
        'unlock': tr('解锁'),
        if ((inlinePin ? pinLabel : null) case final String label)
          'pinLabel': label,
        'busy': _busy,
        if (_failed) 'error': _failureReason,
      };

  Future<void> onEvent(BuildContext context, String? id,
      {String? enteredPin}) async {
    if (id != 'unlock' || _busy) return;
    _busy = true;
    _failed = false;
    _pinError = null;
    notifyListeners();
    var ok = false;
    try {
      ok = await MdAppLock.instance.unlock(context,
          enteredPin: enteredPin, onPinError: (error) => _pinError = error);
    } finally {
      _busy = false;
      _failed = !ok;
      notifyListeners();
    }
  }
}
