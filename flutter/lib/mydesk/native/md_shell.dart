// macOS native main-window shell (custom/macos/md_shell.swift): a native
// sidebar and top bar laid out beside the Flutter view. Flutter owns the
// state and sends it whole ("shellUpdate"); clicks come back as "shellEvent".
import 'dart:async' show unawaited;
import 'dart:convert' show jsonEncode;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart'
    show canBeBlocked, isMacOS, isWindows, shouldBeBlocked;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

import '../wallpaper/preview_effect.dart';
import 'md_coalesced_callback.dart';
import 'md_native.dart';

/// SF Symbol of [p]'s system for native tiles.
String mdPlatformSymbol(Peer p) {
  final s = p.platform.toLowerCase();
  if (s.contains('mac')) return 'apple.logo';
  if (s.contains('ios')) return 'iphone';
  if (s.contains('android')) return 'candybarphone';
  if (s.contains('linux')) return 'terminal.fill';
  return 'square.grid.2x2.fill'; // Windows
}

typedef MdShellEvent = void Function(String type, String? id, Object? value);

/// The mdRemoteConfigGuard rule for native UI: true while a controller may
/// not change this machine's account or settings.
Future<bool> mdRemoteBlocked() async {
  final block = false.obs;
  await shouldBeBlocked(block, canBeBlocked);
  // shouldBeBlocked settles after its 120 ms mouse-time probe.
  await Future<void>.delayed(const Duration(milliseconds: 160));
  return block.value;
}

class MdShell {
  MdShell._();

  /// Local option to fall back to the Flutter sidebar and top bar.
  static const disableOption = 'md-native-shell';

  /// null until the native side has answered; false on Windows/Linux,
  /// macOS < 11, or when turned off with [disableOption].
  static bool? available = mdNativeAvailable ? null : false;

  /// True once the shell is on: the main window's Scaffold goes transparent
  /// (patched in desktop_tab_page.dart by custom/apply.py).
  static final active = false.obs;

  /// macOS: while a dimmed dialog is up the Flutter view covers the whole
  /// window (the dialog centers on it). The page keeps its place by [inset],
  /// applied only while the view has [full] size (md_shell.swift).
  static final dialogInsets =
      ValueNotifier<({EdgeInsets inset, Size full})?>(null);

  /// Whether the main window's attached Flutter view is hidden.
  static final flutterHidden = ValueNotifier<bool>(false);

  static bool _swiftUIPages = false;
  static bool get swiftUIPages => _swiftUIPages;

  static Future<bool>? _probe;
  static MdShellEvent? _onEvent;
  static String? _sent;

  static Future<bool> probe() => _probe ??= () async {
        var ok = false;
        try {
          ok = bind.mainGetLocalOption(key: disableOption) != 'N' &&
              (await mdNativeCall<bool>('shellAvailable') ?? false);
        } catch (_) {
          ok = false;
        }
        if (ok && isWindows) {
          await mdNativeProbeCapabilities();
        }
        if (ok && isMacOS) {
          _swiftUIPages =
              (await mdNativeCall<bool>('shellSwiftUIAvailable')) ?? false;
        }
        available = ok;
        // Becomes true after the first shellUpdate the native side accepts.
        active.value = ok && !isWindows && !isMacOS;
        mdNativeToasts = ok && mdNativeToastsAvailable;
        if (ok) {
          // The main window's engine has no other handler on this channel.
          mdNativeChannel.setMethodCallHandler(_handle);
        }
        return ok;
      }();

  /// Receives native events in a window without the shell (session
  /// windows: sheets and alerts only). Their engines have no other handler.
  static void listen() {
    if (available != true) mdNativeChannel.setMethodCallHandler(_handle);
  }

  static Future<Object?> _handle(MethodCall call) async {
    final args = (call.arguments as Map?) ?? const {};
    if (call.method == 'shellFallback' && isWindows) {
      _fallBack();
      return null;
    }
    if (call.method == 'sheetEvent') {
      _onSheetEvent?.call(
          args['sheet'], args['id'] as String? ?? '', args['value']);
      return null;
    }
    if (call.method == 'settingsEvent') {
      _onSettingsEvent?.call(args['id'] as String?, args['value']);
      return null;
    }
    if (call.method == 'shellInsets') {
      double n(String key) => (args[key] as num?)?.toDouble() ?? 0;
      dialogInsets.value = call.arguments == null
          ? null
          : (
              inset: EdgeInsets.only(left: n('left'), top: n('top')),
              full: Size(n('width'), n('height')),
            );
      return null;
    }
    if (call.method == 'shellFailed' && isMacOS) {
      _fallBack();
      return null;
    }
    if (call.method != 'shellEvent') return null;
    _onEvent?.call(
        args['type'] as String? ?? '', args['id'] as String?, args['value']);
    return null;
  }

  static set onEvent(MdShellEvent? handler) => _onEvent = handler;

  static void Function(String? id, Object? value)? _onSettingsEvent;

  /// Events of the native settings window (settings_native.dart).
  static set onSettingsEvent(
          void Function(String? id, Object? value)? handler) =>
      _onSettingsEvent = handler;

  static void Function(Object? sheet, String id, Object? value)? _onSheetEvent;

  /// Events of the native form sheet (md_sheet.dart).
  static set onSheetEvent(
          void Function(Object? sheet, String id, Object? value)? handler) =>
      _onSheetEvent = handler;

  static Future<void> confirmStartup() async {
    const key = 'md-shell-startup';
    try {
      final trial = bind.mainGetLocalOption(key: key);
      if (!trial.startsWith('pending:')) return;
      final version = await bind.mainGetVersion();
      if (trial.endsWith(':$version')) {
        await bind.mainSetLocalOption(key: key, value: version);
      }
    } catch (error) {
      debugPrint('Could not confirm native shell startup: $error');
    }
  }

  /// Sends [state] unless it equals what was sent last.
  static void update(Map<String, Object?> state) {
    if (available != true) return;
    final encoded = jsonEncode(state);
    if (encoded == _sent) return;
    _sent = encoded;
    mdNativeCall<bool>('shellUpdate', state).then((ok) {
      if (ok != true) {
        _fallBack();
      } else if ((isMacOS || isWindows) &&
          available == true &&
          _sent == encoded) {
        flutterHidden.value = state['hideFlutter'] == true;
        if (isMacOS || state['on'] == true) {
          if (!active.value && state['on'] == true) unawaited(confirmStartup());
          active.value = true;
        }
      }
    });
  }

  static void incomingTimers(Map<String, Object?> state) {
    mdNativeCall<void>('shellIncomingTimers', state);
  }

  /// The native side did not take the state: show the Flutter shell
  /// instead of an empty transparent window.
  static void _fallBack() {
    if (available != true) return;
    _sent = null;
    available = false;
    flutterHidden.value = false;
    if (isMacOS) mdNativeCall<bool>('shellUpdate', const {'on': false});
    active.value = false;
    mdNativeToasts = false;
    mdNativeResetCapabilities();
  }

  static void off({bool showFlutterShell = false}) {
    flutterHidden.value = false;
    update(const {'on': false});
    if (showFlutterShell) active.value = false;
  }

  static final _images = <String, Uint8List>{};
  static final _previewKeys = <String, String>{};

  /// Prepares each Windows preview variant once per wallpaper revision.
  static String? wallpaperPreview(String name, String key, Uint8List bytes) {
    if (available != true) return null;
    final previewName = '$name-preview';
    final previewKey = '$key-preview';
    if (_previewKeys[previewName] != previewKey) {
      _previewKeys[previewName] = previewKey;
      unawaited(_prepareWallpaperPreview(previewName, previewKey, bytes));
    }
    return previewKey;
  }

  static Future<void> _prepareWallpaperPreview(
      String name, String key, Uint8List bytes) async {
    try {
      final preview = await mdRenderPreviewBlur(bytes);
      if (_previewKeys[name] != key || available != true) return;
      if (preview == null) {
        _previewKeys.remove(name);
        return;
      }
      final accepted = await mdNativeCall<bool>('shellImage', {
        'key': key,
        'name': name,
        'bytes': preview,
      });
      if (accepted != true && _previewKeys[name] == key) {
        _previewKeys.remove(name);
      }
    } catch (error) {
      if (_previewKeys[name] == key) _previewKeys.remove(name);
      debugPrint('Unable to blur the device preview: $error');
    }
  }

  /// Hands [bytes] to the native side once (pages then refer to the
  /// returned key) instead of putting them in every update.
  static String? image(String name, Uint8List bytes) {
    if (available != true) return null;
    final key = '$name-${identityHashCode(bytes)}';
    if (!identical(_images[name], bytes)) {
      _images[name] = bytes;
      mdNativeCall('shellImage', {'key': key, 'name': name, 'bytes': bytes});
    }
    return key;
  }
}

/// Tracks the main navigator's routes so the native parts go inert (and dim
/// like Flutter's barrier) while a dialog, popover or pushed page is up.
/// Registered in main.dart through custom/apply.py.
class MdShellRouteObserver extends NavigatorObserver {
  MdShellRouteObserver._();
  static final instance = MdShellRouteObserver._();

  final _routes = <Route<dynamic>>[];
  int _formOverlays = 0;

  /// Bumped after a burst of route changes.
  final revision = ValueNotifier<int>(0);
  late final _revisionUpdate = MdCoalescedCallback(() => revision.value++);

  /// Something sits above the home route.
  bool get blocked => _formOverlays > 0 || _routes.length > 1;

  bool get hasWindowModal =>
      _formOverlays > 0 || _routes.any((route) => route is RawDialogRoute);

  /// Overlay entries do not produce navigator route callbacks.
  Future<T> withFormOverlay<T>(Future<T> Function() show) async {
    if (MdShell.available == false) return show();
    _formOverlays++;
    _changed();
    try {
      return await show();
    } finally {
      _formOverlays--;
      _changed();
    }
  }

  /// An overlay dialog (OverlayDialogManager) is up until [done] completes.
  void trackOverlay(Future<Object?> done) {
    if (MdShell.available == false) return;
    _formOverlays++;
    _changed();
    done.then<void>((_) {}, onError: (_) {}).whenComplete(() {
      _formOverlays--;
      _changed();
    });
  }

  /// Opacity of the top-most barrier, 0 when it has none.
  double get dim {
    if (_formOverlays > 0) return 0.18;
    for (final route in _routes.reversed) {
      if (route is ModalRoute && !route.opaque) {
        final color = route.barrierColor;
        // Color.alpha (not .a): CI's Linux/Windows Flutter 3.22/3.24.
        // ignore: deprecated_member_use
        if (color != null && color.alpha > 0) return color.alpha / 255;
      }
    }
    return 0;
  }

  void _changed() => _revisionUpdate.schedule();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    _changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (isWindows && route is RawDialogRoute<dynamic>) {
      // Keep the Flutter view full-size until the dialog's exit animation ends.
      unawaited(route.completed.then((_) {
        _routes.remove(route);
        _changed();
      }));
      return;
    }
    _routes.remove(route);
    _changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (index >= 0 && newRoute != null) {
      _routes[index] = newRoute;
    } else if (newRoute != null) {
      _routes.add(newRoute);
    }
    _changed();
  }
}
