import 'package:flutter_hbb/common.dart' show showToast;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../i18n/i18n.dart';

/// UU 外设 › 麦克风: send this computer's microphone to the remote side.
/// One way, no prompt on the remote; its own sound keeps coming back.
final _micOn = Expando<bool>('md-mic');

bool mdMicOn(FFI ffi) => _micOn[ffi] ?? false;

Future<void> mdSetMic(FFI ffi, bool on) async {
  if (on == mdMicOn(ffi)) return;
  if (on) {
    final inputs = await bind.mainGetSoundInputs();
    if (inputs.isEmpty) {
      showToast(tr('当前无麦克风设备'));
      return;
    }
  }
  if (ffi.closed) return;
  await bind.sessionSetCommon(
      sessionId: ffi.sessionId, key: 'md-mic', value: on ? 'Y' : 'N');
  _micOn[ffi] = on;
  showToast(tr(on ? '已开启麦克风' : '已关闭麦克风'));
}
