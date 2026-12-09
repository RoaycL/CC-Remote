// Windows and macOS tray (UU Remote's menu): 安全锁定 and 检查更新 (Windows)
// arrive as `<scheme>md-tray/<action>` links, from a running window
// (uni links) or as the link a fresh main window starts with.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart'
    show globalKey, isAppUriLink, showToast, windowOnTop;

import 'i18n/i18n.dart';
import 'security/app_lock.dart' show MdAppLock;
import 'update.dart' show showMdCheckUpdate;

/// True when [url] was a tray action (handled here, not as a connection).
/// [showWindow]: false for the link a fresh main window starts with (its
/// startup shows the window). 检查更新 waits while the app is locked.
bool mdHandleTrayLink(String? url, {bool showWindow = true}) {
  if (!(Platform.isWindows || Platform.isMacOS) || url == null || !isAppUriLink(url)) {
    return false;
  }
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host != 'md-tray') return false;
  if (uri.pathSegments.length != 1) return true;
  switch (uri.pathSegments.single) {
    case 'background':
      // Started hidden by the tray at logon (UU: --auto-run); nothing to show.
      break;
    case 'lock':
      if (showWindow) unawaited(windowOnTop(null));
      if (MdAppLock.instance.available) {
        MdAppLock.instance.lock();
      } else {
        showToast(tr('请先设置解锁 PIN'));
      }
    case 'update':
      if (showWindow) unawaited(windowOnTop(null));
      unawaited(_withContext((context) async {
        if (!MdAppLock.instance.locked) await showMdCheckUpdate(context);
      }));
  }
  return true;
}

/// The main navigator's context, waiting (up to 10 s) while a window that
/// the link just started is still building.
Future<void> _withContext(Future<void> Function(BuildContext) run) async {
  for (var i = 0; i < 50; i++) {
    final context = globalKey.currentContext;
    if (context != null && context.mounted) return run(context);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}
