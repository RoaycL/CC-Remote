import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_hbb/models/platform_model.dart';

import '../native/md_native.dart' show mdNativeChannel;

/// UU 启用触控ID保护密码信息 (macOS). When on, a saved lock-screen password
/// is only sent after a touch (never automatically on connect), and the
/// client lock opens with a touch as well as with its PIN.
const mdTouchIdOption = 'md-touchid-protect';

bool get _mac => !kIsWeb && Platform.isMacOS;

bool mdTouchIdProtect() =>
    _mac && bind.mainGetLocalOption(key: mdTouchIdOption) == 'Y';

Future<bool> mdTouchIdAvailable() async {
  if (!_mac) return false;
  try {
    return await mdNativeChannel.invokeMethod<bool>('touchIdAvailable') ??
        false;
  } catch (_) {
    return false;
  }
}

/// "ok", "cancel" or "unavailable".
Future<String> mdTouchIdVerify(String reason) async {
  if (!_mac) return 'unavailable';
  try {
    return await mdNativeChannel
            .invokeMethod<String>('touchIdVerify', {'reason': reason}) ??
        'unavailable';
  } catch (_) {
    return 'unavailable';
  }
}
