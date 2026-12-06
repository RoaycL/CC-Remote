import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../i18n/i18n.dart';
import 'md_native.dart';
import 'md_sheet.dart';

typedef MdRemotePanelPresenter = Future<int?> Function(Map<String, Object?>);

class MdRemotePanels {
  static bool enabled = false;

  static bool get requested =>
      isWindows
          ? bind.mainGetLocalOption(key: 'md-native-remote-panels') == 'Y'
          : bind.mainGetLocalOption(key: 'md-native-remote-panels') != 'N';
}

Future<T> mdWhileRemoteUnblocked<T>(
  FFI ffi,
  bool Function() current,
  Future<T> Function() run,
  VoidCallback dismiss,
) async {
  final manager = ffi.dialogManager;
  final previous = manager.onOverlayChanged;
  void changed() {
    previous?.call();
    if (!current()) dismiss();
  }

  manager.onOverlayChanged = changed;
  try {
    return await run();
  } finally {
    if (identical(manager.onOverlayChanged, changed)) {
      manager.onOverlayChanged = previous;
    }
  }
}

Future<void> mdConfirmRemoteCommand(
  FFI ffi, {
  required bool restart,
  required String name,
  required bool Function() current,
  required FutureOr<void> Function() run,
}) async {
  bool allowed() =>
      current() &&
      (restart
          ? ffi.ffiModel.permissions['restart'] != false
          : ffi.ffiModel.keyboard && !ffi.ffiModel.viewOnly);
  if (!allowed()) return;
  final title =
      restart ? translate('Restart remote device') : tr('锁定被控端');
  final message = restart
      ? "${translate('Are you sure you want to restart')}\n$name?"
      : name;
  final manager = ffi.dialogManager;
  final generation = mdNativeDismissCount(manager);
  VoidCallback? dismiss;
  final reply = await mdWhileRemoteUnblocked(
    ffi,
    allowed,
    () => mdNativeAlert(
      title: title,
      message: message,
      buttons: [translate('OK'), translate('Cancel')],
      style: restart ? 'warning' : 'info',
      cancel: 1,
      destructive: restart ? 0 : null,
      owner: manager,
      onDismissHandle: (handle) => dismiss = handle,
    ),
    () => dismiss?.call(),
  );
  if (!allowed() || mdNativeDismissCount(manager) != generation) return;
  final confirmed = reply == null
      ? await manager.show<bool>((_, close, __) => CustomAlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              dialogButton('Cancel', onPressed: close, isOutline: true),
              dialogButton('OK', onPressed: () => close(true)),
            ],
            onCancel: close,
            onSubmit: () => close(true),
          ))
      : reply.button == 0;
  if (confirmed == true && allowed()) await run();
}

Future<void> mdShowRemoteCustomQuality(
    FFI ffi, bool Function() current, VoidCallback fallback) async {
  final sid = ffi.sessionId;
  final (quality, fpsOption, publicServer) = await (
    bind.sessionGetCustomImageQuality(sessionId: sid),
    bind.sessionGetOption(sessionId: sid, arg: 'custom-fps'),
    bind.mainIsUsingPublicServer(),
  ).wait;
  if (!current() || MdSheet.busy) return;
  final direct = ConnectionTypeState.find(ffi.id).direct.value ==
      ConnectionType.strDirect;
  final unrestricted = !publicServer || direct;
  final version = ffi.ffiModel.pi.version;
  final hasFps = unrestricted && versionCmp(version, '1.2.0') >= 0;
  final maxQuality = unrestricted && versionCmp(version, '1.2.2') >= 0
      ? kMaxMoreQuality
      : kMaxQuality;

  bool valid(int? value, double min, double max) =>
      value != null && value >= min && value <= max;
  final bitrate = quality?.firstOrNull;
  final fps = int.tryParse(fpsOption ?? '');
  Map<String, Object> field(String id, String label, int value) =>
      {'t': 'field', 'id': id, 'label': label, 'value': '$value'};
  String? error;
  MdSheet? open;
  final shown = await mdWhileRemoteUnblocked(
    ffi,
    current,
    () => MdSheet.show(
      onCreate: (sheet) => open = sheet,
      waitForEventOnClose: true,
      build: () => {
        'remoteSessionID': sid.toString(),
        'title': translate('Custom Image Quality'),
        'error': error,
        'groups': [
          {
            'rows': [
              field('bitrate', "${translate('Bitrate')} (%)",
                  valid(bitrate, kMinQuality, maxQuality)
                      ? bitrate!
                      : kDefaultQuality.toInt()),
              if (hasFps)
                field('fps', translate('FPS'), valid(fps, kMinFps, kMaxFps)
                    ? fps!
                    : kDefaultFps.toInt()),
            ],
          },
        ],
        'buttons': [
          {'id': 'cancel', 'label': translate('Cancel'), 'cancel': true},
          {'id': 'save', 'label': translate('OK'), 'primary': true},
        ],
      },
      onEvent: (sheet, id, value) async {
        if (id == 'cancel' || !current()) {
          await sheet.close();
          return;
        }
        if (id != 'save') return;
        final newBitrate = int.tryParse(mdSheetField(value, 'bitrate'));
        final newFps = int.tryParse(mdSheetField(value, 'fps'));
        if (!valid(newBitrate, kMinQuality, maxQuality) ||
            (hasFps && !valid(newFps, kMinFps, kMaxFps))) {
          error = "${translate('Invalid format')} · "
              "${translate('Bitrate')} ${kMinQuality.toInt()}–${maxQuality.toInt()}%"
              "${hasFps ? ' · FPS ${kMinFps.toInt()}–${kMaxFps.toInt()}' : ''}";
          sheet.refresh();
          return;
        }
        try {
          await bind.sessionSetCustomImageQuality(
              sessionId: sid, value: newBitrate!);
          if (current()) {
            await bind.sessionSetImageQuality(
                sessionId: sid, value: kRemoteImageQualityCustom);
          }
          if (hasFps && current()) {
            await bind.sessionSetCustomFps(sessionId: sid, fps: newFps!);
          }
        } finally {
          await sheet.close();
        }
      },
    ),
    () {
      final sheet = open;
      if (sheet != null) unawaited(sheet.close());
    },
  );
  if (!shown && current()) fallback();
}
