import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart' show ReconnectHandle;
import 'package:url_launcher/url_launcher.dart';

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
  if (!mdNativeAvailable ||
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
  mdNativeAlert(
    title: translate(title),
    message: _translateText(text),
    buttons: [for (final (label, _) in actions) translate(label)],
    style: type.contains('error') || type == 're-input-password'
        ? 'warning'
        : 'info',
    cancel: hasCancel ? actions.indexWhere((a) => a.$1 == 'Cancel') : null,
    countdown: countdown,
    owner: dialogManager,
  ).then((reply) {
    final index = reply?.button ?? -1;
    if (index >= 0 && index < actions.length) actions[index].$2();
  });
  return true;
}

// Same as msgboxContent's translateText in common.dart.
String _translateText(String text) {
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
