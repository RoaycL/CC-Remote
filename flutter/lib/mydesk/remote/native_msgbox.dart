import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart' show ReconnectHandle;
import 'package:url_launcher/url_launcher.dart';

import '../i18n/i18n.dart';
import '../remote_sessions/remote_sessions.dart' show mdClosedByAccount;
import '../native/md_native.dart';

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

  void submit() {
    dialogManager.dismissAll();
    if (onSubmit != null) {
      onSubmit();
    } else if (!type.contains('custom') &&
        desktopType != DesktopType.portForward) {
      closeConnection();
    }
  }

  hasCancel ??= !type.contains('error') &&
      !type.contains('nocancel') &&
      type != 'restarting';
  final withReconnect = reconnect != null &&
      title == 'Connection Error' &&
      reconnectTimeout != null;
  // AppKit order: the first button is the default (Return, rightmost).
  final actions = <(String, VoidCallback)>[
    ('OK', submit),
    if (withReconnect)
      ('Reconnect', () => reconnect(dialogManager, sessionId, false)),
    if (type.contains('hasclose')) ('Close', dialogManager.dismissAll),
    if (hasCancel) ('Cancel', dialogManager.dismissAll),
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
  mdNativeAlert(
    title: mdMsgTitle(title, text),
    message: _translateText(text),
    buttons: [for (final (label, _) in actions) translate(label)],
    style: type.contains('error') || type == 're-input-password'
        ? 'warning'
        : 'info',
    cancel: hasCancel ? actions.indexWhere((a) => a.$1 == 'Cancel') : null,
    countdown: countdown,
    owner: dialogManager,
  ).then((reply) {
    if (reply == null) {
      // Dismissed meanwhile (reconnect, first frame, tab closed): drop it.
      if (mdNativeDismissCount(dialogManager) != dismissCount) return;
      // No native alert (e.g. the window has no view yet): Flutter's.
      _flutterFallback = true;
      try {
        msgBox(sessionId, type, title, text, link, dialogManager,
            hasCancel: hasCancel,
            reconnect: reconnect,
            reconnectTimeout: reconnectTimeout,
            onSubmit: onSubmit,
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
