import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_hbb/common.dart' show OverlayDialogManager, isWindows;
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

import '../remote/session_state.dart';
import 'md_native.dart';
import 'md_remote_panels.dart';

bool get mdWindowsSessionCardsEnabled =>
    isWindows && MdRemotePanels.enabled && mdNativeSessionCardsAvailable;

DesktopTabState? get _remoteTabs {
  if (!mdWindowsSessionCardsEnabled ||
      !Get.isRegistered<DesktopTabController>()) {
    return null;
  }
  final controller = Get.find<DesktopTabController>();
  return controller.tabType == DesktopTabType.remoteScreen
      ? controller.state.value
      : null;
}

FFI? _attachedFfi(TabInfo tab) {
  final page = tab.page;
  if (page is! RemotePage) return null;
  final state = page.toolbarState;
  return state is MyDeskSessionState ? state.connected.value : null;
}

FFI? mdWindowsRemoteSessionFor(OverlayDialogManager manager) {
  final tabs = _remoteTabs;
  if (tabs == null) return null;
  for (final tab in tabs.tabs) {
    final ffi = _attachedFfi(tab);
    if (ffi != null && !ffi.closed && identical(ffi.dialogManager, manager)) {
      return ffi;
    }
  }
  return null;
}

bool mdWindowsRemoteSessionCurrent(FFI ffi, {bool selected = true}) {
  final tabs = _remoteTabs;
  if (tabs == null || ffi.closed) return false;
  if (!selected) {
    return tabs.tabs.any((tab) => identical(_attachedFfi(tab), ffi));
  }
  return tabs.selected >= 0 &&
      tabs.selected < tabs.tabs.length &&
      identical(_attachedFfi(tabs.selectedTabInfo), ffi);
}

Future<MdAlertReply?> mdWindowsSessionCard(
  FFI ffi, {
  required String style,
  required String title,
  required String message,
  required List<String> buttons,
  int? cancel,
  String? checkbox,
  String? passwordPlaceholder,
  Map<String, Object?> details = const {},
  void Function(VoidCallback)? onDismissHandle,
}) {
  if (!mdWindowsRemoteSessionCurrent(ffi)) return Future.value();
  return mdNativeSessionCardAlert({
    'style': style,
    'title': title,
    'message': message,
    'buttons': buttons,
    if (cancel != null) 'cancel': cancel,
    if (checkbox != null) 'checkbox': checkbox,
    if (passwordPlaceholder != null)
      'input': {'secure': true, 'placeholder': passwordPlaceholder},
    'sessionCard': {...details, 'sessionID': ffi.sessionId.toString()},
  }, ffi.dialogManager, onDismissHandle: onDismissHandle);
}
