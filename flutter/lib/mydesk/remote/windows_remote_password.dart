import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/model.dart' show FFI;
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import '../i18n/i18n.dart';
import '../native/md_native.dart';

Future<bool> mdShowWindowsRemotePassword(FFI ffi, SessionID sessionId) async {
  if (!isWindows ||
      desktopType != DesktopType.remote ||
      !mdNativeAlertsAvailable ||
      ffi.id.isEmpty) {
    return false;
  }

  final peerId = ffi.id;
  final dialogManager = ffi.dialogManager;
  final previousDismissCount = mdNativeDismissCount(dialogManager);
  final remember = await bind.sessionGetRemember(sessionId: sessionId);
  if (ffi.closed ||
      remember == null ||
      mdNativeDismissCount(dialogManager) != previousDismissCount) {
    return true;
  }

  dialogManager.dismissAll();
  final dismissCount = mdNativeDismissCount(dialogManager);
  final reply = await mdNativeAlert(
    title: tr('输入对方的验证码'),
    message: tr('正在连接 ID {0}。验证码在对方的“远程协助”页里。', [formatID(peerId)]),
    buttons: [tr('连接'), translate('Cancel')],
    style: 'remote-password',
    cancel: 1,
    checkbox: translate('Remember password'),
    checked: remember,
    input: (
      secure: true,
      placeholder: translate('Verification code'),
      value: ''
    ),
    owner: dialogManager,
  );
  if (ffi.closed || mdNativeDismissCount(dialogManager) != dismissCount) {
    return true;
  }
  if (reply == null) return false;

  void cancel() => closeConnection(id: peerId);

  if (reply.button == 1) {
    cancel();
  } else if (reply.button == 0) {
    final password = reply.text.trim();
    if (password.isEmpty) return false;
    ffi.login('', '', sessionId, password, reply.checked);
    dialogManager.showLoading(translate('Logging in...'), onCancel: cancel);
  }
  return true;
}
