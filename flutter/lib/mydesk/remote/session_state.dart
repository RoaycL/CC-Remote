import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import '../connect.dart' show mdNameHintKey;
import '../i18n/i18n.dart';

class MyDeskSessionState extends ToolbarState {
  final connected = Rxn<FFI>();
  final elapsed = Stopwatch();

  MyDeskSessionState() {
    hide.value = true;
  }

  void onFirstImage(FFI ffi, DesktopTabController? controller) {
    if (controller != null) {
      ffi.shortcutModel.register(kShortcutActionCloseTab, () {
        final tab = controller.state.value.tabs
            .firstWhereOrNull((tab) => tab.key == ffi.id);
        tab?.onTabCloseButton?.call();
      });
    }
    if (connected.value != null) return;
    elapsed.start();
    connected.value = ffi;
  }

  @override
  Future<void> init(SessionID sessionId) async {
    if (initialized.value) return;
    try {
      collapse.value = await bind.sessionGetToggleOption(
              sessionId: sessionId, arg: kOptionCollapseToolbar) ??
          false;
    } finally {
      initialized.value = true;
    }
  }

  @override
  Future<void> switchHide(SessionID sessionId) async {
    hide.toggle();
  }
}

String myDeskDeviceName(String id, FFI? ffi) {
  final alias = bind.mainGetPeerOptionSync(id: id, key: 'alias');
  if (alias.isNotEmpty) return alias;
  final hostname = ffi?.ffiModel.pi.hostname ?? '';
  if (hostname.isNotEmpty) return hostname;
  // Before the peer info arrives: the name the main window showed, then the
  // hostname remembered from an earlier session, and only then the ID.
  final hint = bind.mainGetPeerOptionSync(id: id, key: mdNameHintKey);
  if (hint.isNotEmpty) return hint;
  try {
    final info = (jsonDecode(bind.mainGetPeerSync(id: id)) as Map)['info'];
    final stored = info is Map ? '${info['hostname'] ?? ''}'.trim() : '';
    if (stored.isNotEmpty) return stored;
  } catch (_) {}
  return formatID(id);
}

String myDeskDisplayLabel(int index, Display display) =>
    tr('显示屏{0} ({1}×{2})', [index + 1, display.width, display.height]);

bool myDeskCanSwitchDisplay(FFI ffi) {
  final privacy = PrivacyModeState.find(ffi.id).value;
  return privacy.isEmpty ||
      allowDisplaySwitchInPrivacyMode(ffi.ffiModel.pi, privacy);
}

void myDeskSwitchDisplay(FFI ffi, int index) {
  if (ffi.closed || !myDeskCanSwitchDisplay(ffi)) return;
  final pi = ffi.ffiModel.pi;
  if (index >= pi.displays.length || index == pi.currentDisplay) return;
  if (pi.isSupportMultiDisplay &&
      bind.sessionGetDisplaysAsIndividualWindows(sessionId: ffi.sessionId) ==
          'Y') {
    openMonitorInNewTabOrWindow(index, ffi.id, pi);
  } else {
    openMonitorInTheSameTab(index, ffi, pi, updateCursorPos: false);
  }
}


/// UU 更多 › 全屏状态隐藏悬浮球: hide the floating control-center ball while
/// the session is fullscreen (persisted for all sessions).
const _kHideFloatingBall = 'mydesk-hide-floating-ball';
final myDeskHideFloatingBall =
    (bind.mainGetLocalOption(key: _kHideFloatingBall) == 'Y').obs;

void setMyDeskHideFloatingBall(bool hide) {
  myDeskHideFloatingBall.value = hide;
  bind.mainSetLocalOption(key: _kHideFloatingBall, value: hide ? 'Y' : '');
}
