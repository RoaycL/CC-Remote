import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show CustomAlertDialog, dialogButton, translate;
import 'package:flutter_hbb/common/formatter/id_formatter.dart' show formatID;
import 'package:flutter_hbb/consts.dart' show kMsgboxTextWaitingForImage;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart'
    show DesktopTabController;
import 'package:flutter_hbb/models/model.dart' show FFI, FfiModel;
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../i18n/i18n.dart';
import '../native/md_native.dart';

Widget mdWindowsRemoteConnectingCard(String status, VoidCallback? onCancel) {
  return Builder(builder: (context) {
    final ffi = context.read<FfiModel?>()?.parent.target;
    final peerId = ffi?.id ?? '';
    final connecting = tr('正在连接');
    final title = peerId.isEmpty
        ? connecting
        : '$connecting · ${translate('ID')} ${formatID(peerId)}';
    final progress = translate(status);
    final direct =
        status == kMsgboxTextWaitingForImage ? ffi?.ffiModel.direct : null;
    final message =
        direct == null ? progress : '$progress · ${tr(direct ? '直连' : '中继')}';
    final fallback = CustomAlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        if (onCancel != null) dialogButton('Cancel', onPressed: onCancel),
      ],
      onCancel: onCancel,
    );
    if (ffi == null ||
        peerId.isEmpty ||
        onCancel == null ||
        !mdNativeAlertsAvailable ||
        !Get.isRegistered<DesktopTabController>()) {
      return fallback;
    }

    // The native surface covers the session HWND shared by all its tabs.
    final controller = Get.find<DesktopTabController>();
    return Obx(() {
      if (!_ownsWindow(ffi, controller)) return fallback;
      return _NativeConnectingCard(
        ffi: ffi,
        controller: controller,
        title: title,
        message: message,
        onCancel: onCancel,
        fallback: fallback,
      );
    });
  });
}

bool _ownsWindow(FFI ffi, DesktopTabController controller) {
  final tabs = controller.state.value.tabs;
  return tabs.length == 1 && tabs.single.key == ffi.id;
}

class _NativeConnectingCard extends StatefulWidget {
  const _NativeConnectingCard({
    required this.ffi,
    required this.controller,
    required this.title,
    required this.message,
    required this.onCancel,
    required this.fallback,
  });

  final FFI ffi;
  final DesktopTabController controller;
  final String title;
  final String message;
  final VoidCallback onCancel;
  final Widget fallback;

  @override
  State<_NativeConnectingCard> createState() => _NativeConnectingCardState();
}

class _NativeConnectingCardState extends State<_NativeConnectingCard> {
  VoidCallback? _dismiss;
  bool _showFallback = false;

  @override
  void initState() {
    super.initState();
    unawaited(_show());
  }

  Future<void> _show() async {
    final ffi = widget.ffi;
    final owner = ffi.dialogManager;
    final dismissCount = mdNativeDismissCount(owner);
    bool current() =>
        mounted &&
        !ffi.closed &&
        _ownsWindow(ffi, widget.controller) &&
        mdNativeDismissCount(owner) == dismissCount;

    final caps = await mdNativeProbeCapabilities();
    if (!current()) return;
    final reply = caps['remoteConnecting'] == true
        ? await mdNativeAlert(
            title: widget.title,
            message: widget.message,
            buttons: [translate('Cancel')],
            style: 'remote-connecting',
            cancel: 0,
            owner: owner,
            onDismissHandle: (dismiss) => _dismiss = dismiss,
          )
        : null;
    if (!current()) return;
    if (reply == null) {
      setState(() => _showFallback = true);
    } else if (reply.button == 0) {
      widget.onCancel();
    }
  }

  @override
  void dispose() {
    _dismiss?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _showFallback ? widget.fallback : const SizedBox.shrink();
}
