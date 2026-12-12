import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart'
    show OverlayDialogManager, SessionID, isMacOS;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart' show FFI;
import 'package:get/get.dart';

import '../i18n/i18n.dart';
import 'md_native.dart';
import 'md_remote_panels.dart';

bool get mdMacSessionCardsEnabled => isMacOS && MdRemotePanels.enabled;

class MdMacSessionOwner {
  MdMacSessionOwner._(this._controller, this._tab, this.ffi);

  static MdMacSessionOwner? find(
      SessionID sessionId, OverlayDialogManager owner) {
    if (!Get.isRegistered<DesktopTabController>()) return null;
    final controller = Get.find<DesktopTabController>();
    if (controller.tabType != DesktopTabType.remoteScreen) return null;
    for (final tab in controller.state.value.tabs) {
      if (!Get.isRegistered<FFI>(tag: tab.key)) continue;
      final ffi = Get.find<FFI>(tag: tab.key);
      if (!ffi.closed &&
          ffi.sessionId == sessionId &&
          identical(ffi.dialogManager, owner)) {
        return MdMacSessionOwner._(controller, tab, ffi);
      }
    }
    return null;
  }

  final DesktopTabController _controller;
  final TabInfo _tab;
  final FFI ffi;

  bool get live => !ffi.closed && _controller.state.value.tabs.contains(_tab);

  bool get selected {
    final state = _controller.state.value;
    final index = state.selected;
    return live &&
        index >= 0 &&
        index < state.tabs.length &&
        identical(state.tabs[index], _tab);
  }

  void close() {
    if (live) _controller.closeBy(_tab.key);
  }

  Future<MdAlertReply?> show({
    required String layout,
    required String title,
    required String message,
    required List<String> buttons,
    int? cancel,
    String? checkbox,
    String? passwordPlaceholder,
    String? note,
    String? error,
    String? touchId,
    int? retrySeconds,
    void Function(VoidCallback)? onDismissHandle,
  }) async {
    final owner = ffi.dialogManager;
    final deferTouchId = layout == 'locked' && touchId != null;
    if (!mdMacSessionCardsEnabled ||
        !(deferTouchId ? live : selected) ||
        owner.hasOverlays) {
      return null;
    }
    final generation = mdNativeDismissCount(owner);
    final reply = await mdNativeSessionCardAlert({
      'title': title,
      'message': message,
      'buttons': buttons,
      if (cancel != null) 'cancel': cancel,
      if (checkbox != null) 'checkbox': checkbox,
      if (passwordPlaceholder != null)
        'input': {'placeholder': passwordPlaceholder},
      if (retrySeconds != null)
        'countdown': {'seconds': retrySeconds, 'suffix': tr(' ({0}s)')},
      'sessionCard': {
        'sessionID': ffi.sessionId.toString(),
        'layout': layout,
        if (note != null) 'note': note,
        if (error != null) 'error': error,
        if (touchId != null) 'touchId': touchId,
      },
    }, owner, onDismissHandle: onDismissHandle);
    if (!selected || mdNativeDismissCount(owner) != generation) {
      return const MdAlertReply(-1, '', false);
    }
    return reply;
  }
}
