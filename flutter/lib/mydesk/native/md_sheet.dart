// macOS: a form as a native sheet on the main window (MdFormSheet in
// custom/macos/md_shell.swift). The schema is the settings window's (groups
// of rows, see settings_native.dart) plus title / message / error / buttons;
// Flutter keeps the state, rebuilds it and decides when the sheet closes.
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'md_native.dart';
import 'md_shell.dart';

typedef MdSheetEvent = FutureOr<void> Function(
    MdSheet sheet, String id, Object? value);

class MdSheet {
  MdSheet._(this._token, this._build, this._onEvent, this._listen,
      this._replaceExisting, this._fallbackOnShellFailure);

  /// Whether sheets can be tried: on macOS, or on Windows when md_winui.dll
  /// reports sheet support, unless the main window's shell was turned off.
  /// Session windows never probe the shell (null).
  static bool get available =>
      mdNativeSheetsAvailable && MdShell.available != false;

  // Each window is its own engine: the salt keeps tokens unique app-wide.
  static final _salt = Random().nextInt(1 << 30).toRadixString(36);
  static int _next = 0;
  static MdSheet? _open;

  final String _token;
  final Map<String, Object?> Function() _build;
  final MdSheetEvent _onEvent;
  final List<Listenable> _listen;
  final bool _replaceExisting;
  final bool _fallbackOnShellFailure;
  final _done = Completer<bool>();
  Completer<void>? _event;

  bool get closed => _done.isCompleted;

  /// A sheet is up (here or on another window): an unprompted sheet should
  /// wait rather than replace it.
  static bool get busy => _open != null;

  /// Wait until a Flutter fallback can be reached behind the current sheet.
  static Future<void> waitUntilIdle() async {
    var sheet = _open;
    while (sheet != null) {
      await sheet._done.future;
      sheet = _open;
    }
  }

  /// Shows a sheet; completes when it closes. Returns false (and shows
  /// nothing) when sheets are unavailable, so callers fall back to Flutter.
  /// [build] runs again on [refresh] and whenever one of [listen] changes.
  /// With [replaceExisting] off, a busy window declines the presentation.
  /// [waitForEventOnClose] lets an in-flight write finish before disposal.
  /// [onCreate] gets the sheet right away, e.g. to close it when work that
  /// runs meanwhile is done.
  static Future<bool> show({
    required Map<String, Object?> Function() build,
    required MdSheetEvent onEvent,
    List<Listenable> listen = const [],
    bool waitForEventOnClose = false,
    bool replaceExisting = true,
    bool fallbackOnShellFailure = false,
    void Function(MdSheet sheet)? onCreate,
  }) async {
    if (!available || (!replaceExisting && busy)) return false;
    final sheet = MdSheet._(
        '$_salt-${++_next}', build, onEvent, listen,
        replaceExisting, fallbackOnShellFailure);
    onCreate?.call(sheet);
    MdShell.listen();
    MdShell.onSheetEvent = _dispatch;
    // Close the previous sheet too when it sits on another window.
    final previous = _open;
    if (previous != null) {
      mdNativeCall('sheetClose', {'sheet': previous._token});
      previous._finish();
    }
    _open = sheet;
    for (final l in listen) {
      l.addListener(sheet.refresh);
    }
    final shown = await mdNativeCall<Object?>('sheetShow', sheet._state());
    if (shown != true) {
      sheet._finish(shown: false);
      return false;
    }
    final opened = await sheet._done.future;
    if (waitForEventOnClose) await sheet._event?.future;
    return opened;
  }

  Map<String, Object?> _state() => {
        ..._build(),
        'sheet': _token,
        if (!_replaceExisting) 'replaceExisting': false,
      };

  void refresh() {
    if (closed) return;
    mdNativeCall('sheetUpdate', _state());
  }

  bool _closing = false;

  /// Closes the sheet. If the native side does not confirm, the sheet stays
  /// live (its buttons keep working), so the user can try again.
  Future<void> close() async {
    if (closed || _closing) return;
    _closing = true;
    final ok = await mdNativeCall<bool>('sheetClose', {'sheet': _token});
    _closing = false;
    if (ok == true) _finish();
  }

  /// Closes the native sheet that is open (if any) before a Flutter dialog
  /// shows, which would otherwise sit unreachable behind the modal sheet.
  /// False when it is still open (the dialog should not show then).
  static Future<bool> closeOpen() async {
    final sheet = _open;
    if (sheet == null) return true;
    await sheet.close();
    return sheet.closed;
  }

  void _finish({bool shown = true}) {
    if (closed) return;
    for (final l in _listen) {
      l.removeListener(refresh);
    }
    if (identical(_open, this)) _open = null;
    _done.complete(shown);
  }

  static void _dispatch(Object? token, String id, Object? value) async {
    final sheet = _open;
    if (sheet == null || token != sheet._token) return;
    if (id == '_closed' || id == '_failed') {
      final shellFailed = sheet._fallbackOnShellFailure &&
          value == 'shellLayoutFailed';
      sheet._finish(shown: id == '_closed' && !shellFailed);
      return;
    }
    // One click at a time (a save that is still running ignores repeats).
    if (sheet._event != null) return;
    final event = sheet._event = Completer<void>();
    try {
      await sheet._onEvent(sheet, id, value);
    } finally {
      sheet._event = null;
      event.complete();
    }
  }
}

/// The text typed into a sheet's field [id], from a button event's value.
String mdSheetField(Object? value, String id) {
  final fields = value is Map ? value['fields'] : null;
  return fields is Map ? '${fields[id] ?? ''}' : '';
}
