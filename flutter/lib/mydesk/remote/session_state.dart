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
import '../devices/device_names.dart' show mdSyncedDeviceName;
import '../i18n/i18n.dart';

class MyDeskSessionState extends ToolbarState {
  final connected = Rxn<FFI>();
  final elapsed = Stopwatch();

  MyDeskSessionState() {
    hide.value = true;
  }

  void onFirstImage(FFI ffi, DesktopTabController? controller) {
    ffi.shortcutModel
        .register('md_toggle_floating_ball', toggleMyDeskFloatingBall);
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

String myDeskDeviceName(String id, FFI? ffi, {bool showId = false}) {
  final rawId = id.split('@').first;
  String deviceName(String value) {
    final name = value.trim();
    return !showId && name.split('@').first.replaceAll(' ', '') == rawId
        ? ''
        : name;
  }

  final synced = deviceName(mdSyncedDeviceName(rawId) ?? '');
  if (synced.isNotEmpty) return synced;
  final alias = deviceName(bind.mainGetPeerOptionSync(id: id, key: 'alias'));
  if (alias.isNotEmpty) return alias;
  final hostname = deviceName(ffi?.ffiModel.pi.hostname ?? '');
  if (hostname.isNotEmpty) return hostname;
  final hint = deviceName(bind.mainGetPeerOptionSync(id: id, key: mdNameHintKey));
  if (hint.isNotEmpty) return hint;
  try {
    final info = (jsonDecode(bind.mainGetPeerSync(id: id)) as Map)['info'];
    final stored = info is Map ? deviceName('${info['hostname'] ?? ''}') : '';
    if (stored.isNotEmpty) return stored;
  } catch (_) {}
  return showId ? formatID(id) : tr('远程设备');
}

/// UU names the monitor model (「显示屏 1 (VX2757-2K-PRO)」); hosts older
/// than 1.5.5+110 send none, so those keep the resolution.
String myDeskDisplayLabel(int index, Display display) =>
    display.friendlyName.isNotEmpty
        ? tr('显示屏 {0} ({1})', [index + 1, display.friendlyName])
        : tr('显示屏 {0} ({1}×{2})', [index + 1, display.width, display.height]);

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

/// Ctrl+Alt+G / ⌃⌥O: Rust matches it under the keyboard hook and Flutter
/// sees it otherwise; one press may arrive both ways, so toggle once.
DateTime _lastBallToggle = DateTime.fromMillisecondsSinceEpoch(0);
void toggleMyDeskFloatingBall() {
  final now = DateTime.now();
  if (now.difference(_lastBallToggle) < const Duration(milliseconds: 400)) {
    return;
  }
  _lastBallToggle = now;
  setMyDeskHideFloatingBall(!myDeskHideFloatingBall.value);
}

void setMyDeskHideFloatingBall(bool hide) {
  myDeskHideFloatingBall.value = hide;
  bind.mainSetLocalOption(key: _kHideFloatingBall, value: hide ? 'Y' : '');
}
