import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart'
    show isMacOS, isWeb, isWindows, showToast, translate;
import 'package:flutter_hbb/models/platform_model.dart';

import '../i18n/i18n.dart';
import 'md_shell.dart' show MdShell, MdShellRouteObserver;

/// Native AppKit pieces behind the "mydesk/native" channel (macOS only; see
/// custom/macos/md_native.swift). Every call returns null when the native
/// side is unavailable so callers can fall back to the Flutter path.
const mdNativeChannel = MethodChannel('mydesk/native');

bool get mdNativeAvailable => (isMacOS || isWindows) && !isWeb && !_mdNativeOff();

/// Capabilities reported by the Windows native DLL (probed once per engine).
/// On macOS all native capabilities are built-in and need no probe.
Map<String, bool>? _capabilities;
Future<Map<String, bool>>? _capabilitiesProbe;

/// Probes the native side once for W4/W5 capabilities (sheet, alert, menu,
/// toast). Old Windows DLLs, opt-out configs, or unattached windows resolve to
/// an empty map so Flutter fallbacks stay unchanged.
Future<Map<String, bool>> mdNativeProbeCapabilities() {
  if (!isWindows || !mdNativeAvailable) {
    return Future<Map<String, bool>>.value(const {});
  }
  if (_capabilities != null) {
    return Future<Map<String, bool>>.value(_capabilities!);
  }
  return _capabilitiesProbe ??= () async {
    final raw = await mdNativeCall<Map<Object?, Object?>>('capabilities');
    final map = <String, bool>{};
    if (raw != null) {
      for (final entry in raw.entries) {
        if (entry.key is String && entry.value is bool) {
          map[entry.key as String] = entry.value as bool;
        }
      }
    }
    _capabilities = map;
    return map;
  }();
}

/// Probes native capabilities once for a Windows session window engine
/// (remote desktop, file transfer, port forward, terminal, view camera) and
/// enables native toasts when reported. No-op on macOS and other platforms.
Future<void> mdNativeProbeSessionWindow() async {
  if (!isWindows || !mdNativeAvailable) return;
  final caps = await mdNativeProbeCapabilities();
  if (caps['toast'] == true) {
    mdNativeToasts = true;
  }
}

bool get mdNativeSessionCardsAvailable =>
    isWindows && mdNativeAlertsAvailable && _capabilities?['sessionCards'] == true;

/// Disables probed Windows W4 capabilities when the main shell falls back.
void mdNativeResetCapabilities() {
  if (isWindows) {
    _capabilities = const {};
    _capabilitiesProbe = null;
  }
}

bool _mdCap(String name) {
  if (!mdNativeAvailable) return false;
  if (isMacOS) return true;
  if (!isWindows) return false;
  return _capabilities?[name] == true;
}

bool mdNativeSessionSheets = false;
bool get mdNativeSheetsAvailable =>
    _mdCap('sheet') || (isWindows && mdNativeAvailable && mdNativeSessionSheets);
bool get mdNativeAlertsAvailable => _mdCap('alert');
bool get mdNativeMenusAvailable => _mdCap('menu');
bool get mdNativeToastsAvailable => _mdCap('toast');
bool get mdNativeIncomingAvailable => _mdCap('incoming');

/// md-native-shell=N (read once per engine) turns every native piece off —
/// shell, settings, sheets, alerts and menus — in all windows.
bool? _off;
bool _mdNativeOff() {
  if (_off != null) return _off!;
  try {
    return _off = bind.mainGetLocalOption(key: 'md-native-shell') == 'N';
  } catch (_) {
    return false; // Not ready yet: ask again next time.
  }
}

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

/// Main window with the native shell: [showToast] as a native HUD
/// (the window's Flutter view may be hidden). Returns false to let Flutter
/// draw it; a failed native call falls back to Flutter too.
bool mdNativeToast(String text, Duration timeout) {
  if (!mdNativeToastsAvailable || _toastFallback || !mdNativeToasts) {
    return false;
  }
  mdNativeCall<bool>('toast', {
    'text': text,
    'seconds': timeout.inMilliseconds / 1000,
  }).then((ok) {
    if (ok == true) return;
    // Declined (e.g. the window is ordered out): a Flutter toast would sit
    // unseen under a hidden Flutter view, so drop it then.
    if (MdShell.flutterHidden.value) return;
    _toastFallback = true;
    try {
      showToast(text, timeout: timeout);
    } finally {
      _toastFallback = false;
    }
  });
  return true;
}

/// Upstream models call BotToast.showText directly (custom/apply.py points
/// them here): the native HUD when the shell is on, else BotToast as before.
void mdBotToast({required String text, Color? contentColor}) {
  if (mdNativeToast(text, const Duration(seconds: 2))) return;
  if (contentColor == null) {
    BotToast.showText(text: text);
  } else {
    BotToast.showText(text: text, contentColor: contentColor);
  }
}

/// OverlayDialogManager.show (custom/apply.py): main-window dialogs are
/// overlay entries, not routes; count them so the native shell goes inert
/// and the Flutter view stays visible while one is up.
void mdTrackOverlayDialog(bool mainWindow, Future<Object?> done) {
  if (mainWindow) MdShellRouteObserver.instance.trackOverlay(done);
}

/// Set by the main window once its native shell is on (MdShell.probe).
bool mdNativeToasts = false;
var _toastFallback = false;

/// macOS: a double click on our custom title bar does what System Settings >
/// Desktop & Dock > "Double-click a window's title bar to" says (zoom, fill,
/// minimise or nothing). Returns the new zoomed state, or null to fall back.
Future<bool?> mdTitleBarDoubleClick() => isMacOS
    ? mdNativeCall<bool>('titleBarDoubleClick')
    : Future<bool?>.value(null);

class MdAlertReply {
  const MdAlertReply(this.button, this.text, this.checked);

  /// Index into the buttons, or -1 when the sheet was dismissed by code.
  final int button;
  final String text;
  final bool checked;
}

/// macOS: a native alert sheet on this window (NSAlert). [buttons] are in
/// AppKit order: the first is the default (Return) and sits rightmost.
/// Returns null when the native side is unavailable (fall back to Flutter).
Future<MdAlertReply?> mdNativeAlert({
  required String title,
  String message = '',
  required List<String> buttons,
  String style = 'info',
  int? cancel,
  int? destructive,
  String? checkbox,
  bool checked = false,
  ({bool secure, String placeholder, String value})? input,
  ({int index, int seconds, bool auto})? countdown,
  Map<String, String>? lanVerification,
  Object? owner,
  void Function(VoidCallback)? onDismissHandle,
}) async {
  if (!mdNativeAlertsAvailable) return null;
  final id = 'a${++_alertSeq}';
  final entry = (owner: owner, id: id, style: style);
  _alerts.add(entry);
  try {
    final reply = _alertCall(id, title, message, buttons, style, cancel,
        destructive, checkbox, checked, input, countdown, lanVerification);
    onDismissHandle?.call(() {
      if (_alerts.contains(entry)) {
        mdNativeCall<void>('dismissAlerts', {'ids': [id]});
      }
    });
    return await reply;
  } finally {
    _alerts.remove(entry);
  }
}

Future<MdAlertReply?> mdNativeSessionCardAlert(
  Map<String, Object?> args,
  Object owner, {
  void Function(VoidCallback)? onDismissHandle,
}) async {
  if (!mdNativeAlertsAvailable) return null;
  final id = 'a${++_alertSeq}';
  final entry = (owner: owner, id: id, style: null);
  _alerts.add(entry);
  try {
    final pending = mdNativeCall<Map<Object?, Object?>>('alert', {...args, 'id': id});
    onDismissHandle?.call(() {
      if (_alerts.contains(entry)) {
        mdNativeCall<void>('dismissAlerts', {'ids': [id]});
      }
    });
    final reply = await pending;
    return reply == null
        ? null
        : MdAlertReply(
            reply['button'] as int? ?? -1,
            reply['text'] as String? ?? '',
            reply['checked'] == true,
          );
  } finally {
    _alerts.remove(entry);
  }
}

final _dismissed = Expando<int>();

/// How often [owner] dismissed its alerts; a reply that arrives after a
/// change belongs to a prompt that is no longer wanted.
int mdNativeDismissCount(Object owner) => _dismissed[owner] ?? 0;

/// Open alerts, oldest first (AppKit stacks a newer one on top).
final _alerts = <({Object? owner, String id, String? style})>[];
var _alertSeq = 0;

/// Closes the native alerts only if [owner] (e.g. a session's dialog
/// manager) opened one of them, so another tab's dismissAll leaves them
/// alone — also when a later alert of someone else is stacked on top.
void mdNativeDismissFor(Object owner) {
  if (!mdNativeAlertsAvailable) return;
  _dismissed[owner] = mdNativeDismissCount(owner) + 1;
  final ids = [
    for (final a in _alerts)
      if (identical(a.owner, owner)) a.id
  ];
  if (ids.isEmpty) return;
  mdNativeCall<void>('dismissAlerts', {'ids': ids});
}

void mdNativeDismissConnectingFor(Object owner) {
  if (!isWindows) return;
  final ids = [
    for (final alert in _alerts)
      if (identical(alert.owner, owner) && alert.style == 'remote-connecting')
        alert.id,
  ];
  if (ids.isNotEmpty) mdNativeCall<void>('dismissAlerts', {'ids': ids});
}

Future<MdAlertReply?> _alertCall(
  String id,
  String title,
  String message,
  List<String> buttons,
  String style,
  int? cancel,
  int? destructive,
  String? checkbox,
  bool checked,
  ({bool secure, String placeholder, String value})? input,
  ({int index, int seconds, bool auto})? countdown,
  Map<String, String>? lanVerification,
) async {
  final reply = await mdNativeCall<Map<Object?, Object?>>('alert', {
    'id': id,
    'title': title,
    'message': message,
    'buttons': buttons.isEmpty ? [translate('OK')] : buttons,
    'style': style,
    if (lanVerification != null) 'lanVerification': lanVerification,
    if (cancel != null) 'cancel': cancel,
    if (destructive != null) 'destructive': destructive,
    if (checkbox != null) 'checkbox': checkbox,
    'checked': checked,
    if (input != null)
      'input': {
        'secure': input.secure,
        'placeholder': input.placeholder,
        'value': input.value,
      },
    if (countdown != null)
      'countdown': {
        'index': countdown.index,
        'seconds': countdown.seconds,
        'suffix': tr(' ({0}s)'),
        'auto': countdown.auto,
      },
  });
  if (reply == null) return null;
  return MdAlertReply(
    reply['button'] as int? ?? -1,
    reply['text'] as String? ?? '',
    reply['checked'] == true,
  );
}

/// Closes this window's native alert sheet, if any (its reply is -1).
Future<void> mdNativeDismissAlerts() => mdNativeAlertsAvailable
    ? mdNativeCall<void>('dismissAlerts')
    : Future<void>.value();

/// One entry of a native pop-up menu: an item returning [value], or a
/// separator. [symbol] is an SF Symbol name (UU Mac menus show them).
class MdNativeMenuItem {
  const MdNativeMenuItem(
    this.value,
    this.label, {
    this.symbol,
    this.destructive = false,
    this.enabled = true,
  });
  const MdNativeMenuItem.separator()
      : value = null,
        label = '',
        symbol = null,
        destructive = false,
        enabled = false;

  final String? value;
  final String label;
  final String? symbol;
  final bool destructive;
  final bool enabled;
}

/// [items] as md_native.swift menu nodes; a chosen node's id is its index.
List<Map<String, Object>> mdNativeMenuNodes(List<MdNativeMenuItem> items) => [
      for (final (index, item) in items.indexed)
        item.value == null && !item.enabled
            ? {'t': 'sep'}
            : {
                't': 'item',
                'id': index,
                'label': item.label,
                'enabled': item.enabled,
                if (item.symbol != null) 'symbol': item.symbol!,
                if (item.destructive) 'destructive': true,
              },
    ];

/// macOS: pops up an NSMenu under [anchor] and returns the chosen value.
/// Returns null when dismissed; [available] is false when the native side is
/// missing, so the caller shows its Flutter menu instead.
Future<({bool available, String? value})> mdNativePopUpMenu(
  BuildContext anchor,
  List<MdNativeMenuItem> items, {
  bool alignLeft = false,
  double gap = 6,
}) async {
  final box = anchor.findRenderObject() as RenderBox?;
  if (!mdNativeMenusAvailable || box == null || !box.hasSize) {
    return (available: false, value: null);
  }
  final rect = box.localToGlobal(Offset.zero) & box.size;
  final int? chosen;
  try {
    chosen = await mdNativeChannel.invokeMethod<int>('popUpMenu', {
      'items': mdNativeMenuNodes(items),
      'anchor': [rect.left, rect.top, rect.right, rect.bottom],
      'align': alignLeft ? 'left' : 'right',
      'gap': gap,
    });
  } on MissingPluginException {
    return (available: false, value: null);
  } on PlatformException {
    return (available: false, value: null);
  }
  return (
    available: true,
    value: chosen != null && chosen >= 0 && chosen < items.length
        ? items[chosen].value
        : null,
  );
}
