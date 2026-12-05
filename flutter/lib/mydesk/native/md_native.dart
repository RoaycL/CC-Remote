import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show isMacOS, isWeb;

/// Native AppKit pieces behind the "mydesk/native" channel (macOS only; see
/// custom/macos/md_native.swift). Every call returns null when the native
/// side is unavailable so callers can fall back to the Flutter path.
const mdNativeChannel = MethodChannel('mydesk/native');

bool get mdNativeAvailable => isMacOS && !isWeb;

Future<T?> mdNativeCall<T>(String method, [Object? arguments]) async {
  if (!mdNativeAvailable) return null;
  try {
    return await mdNativeChannel.invokeMethod<T>(method, arguments);
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

/// macOS: a double click on our custom title bar does what System Settings >
/// Desktop & Dock > "Double-click a window's title bar to" says (zoom, fill,
/// minimise or nothing). Returns the new zoomed state, or null to fall back.
Future<bool?> mdTitleBarDoubleClick() =>
    mdNativeCall<bool>('titleBarDoubleClick');
