import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart' show FFI, ReconnectHandle;
import 'package:url_launcher/url_launcher.dart';

import '../i18n/i18n.dart';
import '../remote_sessions/remote_sessions.dart' show mdClosedByAccount;
import '../native/md_macos_session_dialog.dart';
import '../native/md_native.dart';
import '../native/md_windows_session_cards.dart';

/// macOS: upstream msgBox (connection errors, notices) as a native alert
/// sheet on the session window, with the same buttons and actions as the
/// Flutter dialog. Returns false (caller shows the Flutter dialog) for
/// progress messages without a real choice, or when native is unavailable.
bool mdNativeMsgBox(
  SessionID sessionId,
  String type,
  String title,
  String text,
  String link,
  OverlayDialogManager dialogManager, {
  bool? hasCancel,
  ReconnectHandle? reconnect,
  int? reconnectTimeout,
  VoidCallback? onSubmit,
  int? submitTimeout,
}) {
  if (_flutterFallback ||
      !mdNativeAlertsAvailable ||
      type == 'connecting' ||
      type.contains('success') ||
      type.contains('nook') ||
      type.contains('insecure-connection')) {
    return false;
  }

  final scopedClose =
      isMacOS && desktopType == DesktopType.remote && !type.contains('custom');
  final session =
      scopedClose ? MdMacSessionOwner.find(sessionId, dialogManager) : null;
  void submit() {
    dialogManager.dismissAll();
    if (onSubmit != null) {
      onSubmit();
    } else if (scopedClose) {
      session?.close();
    } else if (!type.contains('custom') &&
        desktopType != DesktopType.portForward) {
      closeConnection();
    }
  }

  final cancelButton = hasCancel ??
      (!type.contains('error') &&
          !type.contains('nocancel') &&
          type != 'restarting');
  final withReconnect = reconnect != null &&
      title == 'Connection Error' &&
      reconnectTimeout != null;
  // AppKit order: the first button is the default (Return, rightmost).
  final actions = <(String, VoidCallback)>[
    ('OK', submit),
    if (withReconnect)
      ('Reconnect', () => reconnect(dialogManager, sessionId, false)),
    if (type.contains('hasclose')) ('Close', dialogManager.dismissAll),
    if (cancelButton) ('Cancel', dialogManager.dismissAll),
    if (link.isNotEmpty)
      (
        'JumpLink',
        () {
          if (link.startsWith('http')) launchUrl(Uri.parse(link));
        }
      ),
  ];
  final countdown = submitTimeout != null
      ? (index: 0, seconds: submitTimeout, auto: true)
      : withReconnect
          ? (index: 1, seconds: reconnectTimeout, auto: false)
          : null;
  final dismissCount = mdNativeDismissCount(dialogManager);
  final disconnected = mdMacSessionCardsEnabled &&
      scopedClose &&
      type == 'error' &&
      title == 'Connection Error' &&
      !cancelButton &&
      link.isEmpty &&
      submitTimeout == null;
  final messageTitle = mdMsgTitle(title, text);
  final message = _translateText(text);
  Future<MdAlertReply?> present() async {
    if (disconnected) {
      if (session == null || !session.selected) return null;
      final card = await session.show(
        layout: 'disconnected',
        title:
            session.ffi.ffiModel.pi.isSet.value ? tr('当前连接已断开') : messageTitle,
        message: message,
        buttons: [
          tr('关闭'),
          if (withReconnect) translate('Reconnect'),
        ],
        retrySeconds: withReconnect ? reconnectTimeout : null,
      );
      if (card != null) return card;
    }
    return mdNativeAlert(
      title: messageTitle,
      message: message,
      buttons: [for (final (label, _) in actions) translate(label)],
      style: type.contains('error') || type == 're-input-password'
          ? 'warning'
          : 'info',
      cancel: cancelButton ? actions.indexWhere((a) => a.$1 == 'Cancel') : null,
      countdown: countdown,
      owner: dialogManager,
    );
  }

  present().then((reply) {
    if (scopedClose && session?.live == false) return;
    if ((reply == null || scopedClose) &&
        mdNativeDismissCount(dialogManager) != dismissCount) {
      return;
    }
    if (reply == null ||
        (disconnected && reply.button < 0 && session?.selected == false)) {
      // No native alert (e.g. the window has no view yet): Flutter's.
      _flutterFallback = true;
      try {
        msgBox(sessionId, type, title, text, link, dialogManager,
            hasCancel: cancelButton,
            reconnect: reconnect,
            reconnectTimeout: reconnectTimeout,
            onSubmit: scopedClose && onSubmit == null ? submit : onSubmit,
            submitTimeout: submitTimeout);
      } finally {
        _flutterFallback = false;
      }
      return;
    }
    final index = reply.button;
    if (index >= 0 && index < actions.length) actions[index].$2();
  });
  return true;
}

const _closedByPeer = 'Closed manually by the peer';

bool mdShowWindowsDisconnected(
  FFI ffi,
  String type,
  String title,
  String text,
  String link, {
  required Future<void> Function() onClose,
}) {
  bool live() => mdWindowsRemoteSessionCurrent(ffi, selected: false);
  if (type != 'error' || title != 'Connection Error' || link.isNotEmpty ||
      (text != _closedByPeer && text != mdClosedByAccount) || !live()) {
    return false;
  }
  final manager = ffi.dialogManager;
  manager.dismissAll();
  final generation = mdNativeDismissCount(manager);
  bool current() => live() && mdNativeDismissCount(manager) == generation;
  final message = _translateText(text);
  final heading = mdMsgTitle(title, text);
  final reconnect = translate('Reconnect');
  final close = tr('关闭');
  void retry() {
    if (current()) ffi.ffiModel.reconnect(manager, ffi.sessionId, false);
  }

  Future<void> end() async {
    if (current()) await onClose();
  }

  Future<void> show() async {
    final reply = await mdWindowsSessionCard(
      ffi,
      title: heading,
      message: message,
      buttons: [reconnect, close],
      cancel: 1,
      style: 'session-disconnected',
    );
    if (!current()) return;
    switch (reply?.button) {
      case 0:
        if (mdWindowsRemoteSessionCurrent(ffi)) retry();
        return;
      case 1:
        if (mdWindowsRemoteSessionCurrent(ffi)) await end();
        return;
    }
    unawaited(manager.show((_, dismiss, __) => CustomAlertDialog(
      title: Text(heading),
      content: createDialogContent(message),
      actions: [
        dialogButton(close, onPressed: () { dismiss(); unawaited(end()); }),
        dialogButton(reconnect, onPressed: retry),
      ],
      onCancel: () { dismiss(); unawaited(end()); },
    )));
  }
  unawaited(show());
  return true;
}

/// Dialog title; the remote side ending the session reads like UU's
/// 「当前连接已断开」 instead of 「连接错误」.
String mdMsgTitle(String title, String text) =>
    text == _closedByPeer || text == mdClosedByAccount
        ? tr('当前连接已断开')
        : translate(title);

Widget mdConnectionErrorContent(String text) =>
    createDialogContent(_translateText(text));

var _flutterFallback = false;

// Same as msgboxContent's translateText in common.dart.
String _translateText(String text) {
  if (text == _closedByPeer) return tr('被控端已断开连接。');
  if (text == mdClosedByAccount) return tr('远控已在同账号的其他设备上断开。');
  if (text.indexOf('Failed') == 0 && text.indexOf(': ') > 0) {
    return text.split(': ').map(translate).join(': ');
  }
  final words = text.split(' ');
  if (words.length > 1 && words[0].endsWith('_tip')) {
    final rest = text.substring(words[0].length + 1);
    return '${translate(words[0])} ${translate(rest)}';
  }
  return translate(text);
}
