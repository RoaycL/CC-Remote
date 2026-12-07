// macOS native shell: state and events of the native 设备详情 page
// (MdDevicePage in custom/macos/md_shell.swift). Mirrors device_page.dart and
// remote_sessions_panel.dart; Flutter keeps running every action.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isWindows, showToast;
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../devices/device_actions.dart';
import '../devices/device_groups.dart' show isThisDevice;
import '../i18n/i18n.dart';
import '../native/md_shell.dart';
import '../remote_sessions/remote_sessions.dart';
import '../wake/wake_model.dart';
import '../wallpaper/wallpaper_service.dart';
import '../widgets/device_sheets.dart';
import '../widgets/remote_sessions_panel.dart' show mdRemoteSessionType;

/// Disconnects that are waiting for the device to confirm (the Flutter
/// panel keeps these in its State).
class MdDeviceNative extends ChangeNotifier {
  MdDeviceNative._();
  static final instance = MdDeviceNative._();

  final Set<String> _pending = {};
  final Set<String> _pendingAll = {};

  void _set(String device, String? session, bool on) {
    final set = session == null ? _pendingAll : _pending;
    final key = session ?? device;
    if (on ? set.add(key) : set.remove(key)) notifyListeners();
  }
}

String _platformKind(Peer p) {
  final s = p.platform.toLowerCase();
  if (s.contains('mac')) return 'mac';
  if (s.contains('android') || s.contains('ios')) return 'mobile';
  if (s.contains('linux')) return 'linux';
  return 'windows';
}

String _platformSymbol(String platform) {
  final s = platform.toLowerCase();
  if (s.contains('mac')) return 'apple.logo';
  if (s.contains('ios')) return 'iphone';
  if (s.contains('android')) return 'candybarphone';
  if (s.contains('linux')) return 'terminal.fill';
  if (s.contains('web')) return 'globe';
  return 'pc';
}

String _toolSymbol(MdTool t) => switch (t) {
      MdTool.fileTransfer => 'folder',
      MdTool.viewOnly => 'play.rectangle',
      MdTool.terminal => 'terminal',
      MdTool.portForward => 'arrow.left.arrow.right',
      MdTool.viewCamera => 'video',
      MdTool.terminalAdmin => 'lock.shield',
      MdTool.rdp => 'display',
      MdTool.requestApproval => 'person.crop.circle.badge.checkmark',
      MdTool.wakeOnLan => 'power.circle',
      MdTool.createShortcut => 'plus.rectangle.on.rectangle',
      MdTool.restart => 'arrow.clockwise',
      MdTool.shutdown => 'power',
    };

/// The native page's state for [p].
Map<String, Object?> mdDeviceNative(Peer p) {
  final isSelf = isThisDevice(p);
  final online = mdPeerOnline(p) && !isSelf;
  final selfId = MdDevices.instance.selfId;
  final sessions = MdRemoteSessions.instance.sessionsOf(p.id);
  final connected = online &&
      selfId.isNotEmpty &&
      sessions.any((s) =>
          s.controllerId == selfId && (s.type == 'remote' || s.type == 'view'));
  final canWake = !isSelf && mdCanWake(p);
  final wake = MdWake.instance.stateOf(p.id);
  final waking = wake == MdWakeState.sending ||
      wake == MdWakeState.sent ||
      wake == MdWakeState.waitingOnline;
  final caption = switch (wake) {
    MdWakeState.sending => tr('正在发送开机指令…'),
    MdWakeState.sent || MdWakeState.waitingOnline => tr('已发送开机指令，等待设备上线…'),
    MdWakeState.failed => mdWakeFailureText(MdWake.instance.failureOf(p.id)),
    _ => tr('远程开机'),
  };
  final image = MdWallpapers.instance.imageFor(p.id);
  final wallpaperName = 'wp-${p.id}';
  final wallpaper =
      image is MemoryImage ? MdShell.image(wallpaperName, image.bytes) : null;
  final wallpaperPreview =
      isWindows && online && wallpaper != null && image is MemoryImage
          ? MdShell.wallpaperPreview(wallpaperName, wallpaper, image.bytes)
          : null;
  final tools = MdDeviceActions.instance.pinned
      .where((t) => mdToolVisible(p, t))
      .map((t) => {
            'id': t.name,
            'symbol': _toolSymbol(t),
            'label': mdToolLabel(t),
            'enabled': mdToolEnabled(p, t),
          })
      .toList();
  return {
    'kind': 'device',
    'id': p.id,
    'hero': {
      'platform': _platformKind(p),
      if (wallpaper != null) 'wallpaper': wallpaper,
      if (wallpaperPreview != null) 'wallpaperPreview': wallpaperPreview,
      'online': online,
      'self': isSelf,
      'connected': connected,
      'canWake': canWake,
      'waking': waking,
      'caption': caption,
      'captionError': wake == MdWakeState.failed,
      'enter': tr('进入桌面'),
      'connectedText': tr('已建立远程连接'),
      'showWindow': tr('显示远控窗口'),
      'selfText': tr('这是本机，不能远程控制自己'),
      'powerTip': waking ? tr('正在开机…') : tr('远程开机'),
    },
    'tools': tools,
    'more': tr('更多工具'),
    'moreMenu': _moreMenu(p),
    if (sessions.isNotEmpty) 'sessions': _sessions(p.id, sessions, selfId),
  };
}

/// 「调整顺序…」 in the 更多工具 menu (tools use their MdTool index).
const _editOrder = 1000;

/// 更多工具 as a native menu: pinned tools, then the rest, then 调整顺序.
List<Map<String, Object?>> _moreMenu(Peer p) {
  final pinned = MdDeviceActions.instance.pinned;
  final supported = [
    for (final i in MdDeviceActions.instance.allTools)
      if (mdToolVisible(p, i.tool)) i.tool
  ];
  Map<String, Object?> item(MdTool t) {
    final enabled = mdToolEnabled(p, t);
    return {
      't': 'item',
      'id': t.index,
      'label': mdToolLabel(t),
      'symbol': _toolSymbol(t),
      'enabled': enabled,
      if (!enabled) 'subtitle': mdToolDisabledHint(p, t),
    };
  }

  final first = pinned.where(supported.contains).toList();
  final rest = supported.where((t) => !pinned.contains(t)).toList();
  return [
    ...first.map(item),
    if (first.isNotEmpty && rest.isNotEmpty) {'t': 'sep'},
    ...rest.map(item),
    {'t': 'sep'},
    {'t': 'item', 'id': _editOrder, 'label': tr('调整顺序…')},
  ];
}

Map<String, Object?> _sessions(
    String device, List<MdRemoteSession> sessions, String selfId) {
  final pending = MdDeviceNative.instance;
  final all = pending._pendingAll.contains(device);
  final mine = sessions.where((s) => s.sameAccount).toList();
  final others = sessions.where((s) => !s.sameAccount).toList();
  final controllers = mine.map((s) => s.controllerId).toSet().length;
  final external = others.map((s) => s.controllerId).toSet().length;
  final target = tr('此电脑');
  final headline = external == 0
      ? tr('当前有 {0} 台本账号设备正在控制{1}', [controllers, target])
      : controllers == 0
          ? tr('当前有 {0} 台外部设备正在控制{1}', [external, target])
          : tr('当前有 {0} 台设备正在控制{1}', [controllers + external, target]);
  final byMe =
      selfId.isNotEmpty && sessions.every((s) => s.controllerId == selfId);
  Map<String, Object?> row(MdRemoteSession s) {
    final busy = all || pending._pending.contains(s.id);
    return {
      'id': s.id,
      'name': s.controllerName.isNotEmpty ? s.controllerName : s.controllerId,
      'symbol': _platformSymbol(s.platform),
      if (selfId.isNotEmpty && s.controllerId == selfId) 'me': tr('本机'),
      'type': mdRemoteSessionType(s.type),
      'since': s.startedAt.millisecondsSinceEpoch,
      'busy': busy,
      'disconnect': busy ? tr('正在断开…') : tr('断开远控'),
    };
  }

  return {
    'title': tr('被控中'),
    'headline': byMe ? tr('本机正在控制{0}', [target]) : headline,
    'all': all ? tr('正在断开…') : tr('断开所有远控'),
    'allBusy': all,
    // 「连接时长 {0}」: the page fills in the running time every second.
    'elapsed': tr('连接时长 {0}', ['{0}']),
    'groups': [
      if (mine.isNotEmpty)
        {'label': tr('本账号设备'), 'rows': mine.map(row).toList()},
      if (others.isNotEmpty)
        {'label': tr('外部设备'), 'rows': others.map(row).toList()},
    ],
  };
}

/// Runs what the native page reports clicked. [blocked] is the
/// mdRemoteConfigGuard rule (a controller may not change this machine).
Future<void> mdDeviceNativeEvent(BuildContext context, Peer p, String? id,
    Object? value, Future<bool> Function() blocked) async {
  switch (id) {
    case 'enter':
    case 'showWindow':
      await mdConnect(context, p.id);
    case 'wake':
      await mdWakePeer(context, p);
    case 'tool':
      final tool = MdTool.values.where((t) => t.name == value).firstOrNull;
      if (tool != null && mdToolEnabled(p, tool)) {
        await mdRunTool(context, p, tool);
      }
    case 'more':
      await showMdMoreTools(context, p);
    case 'moreMenu':
      if (value == _editOrder) {
        await showMdMoreTools(context, p, edit: true);
        return;
      }
      final tool = value is int && value >= 0 && value < MdTool.values.length
          ? MdTool.values[value]
          : null;
      if (tool != null && mdToolEnabled(p, tool)) {
        await mdRunTool(context, p, tool);
      }
    case 'disconnect':
    case 'disconnectAll':
      if (await blocked() || !context.mounted) return;
      await _disconnect(context, p.id, id == 'disconnect' ? '$value' : null);
  }
}

Future<void> _disconnect(
    BuildContext context, String device, String? session) async {
  final pending = MdDeviceNative.instance;
  pending._set(device, session, true);
  final ok =
      await MdRemoteSessions.instance.disconnect(device, sessionId: session);
  if (!ok) {
    pending._set(device, session, false);
    showToast(tr('断开失败，请稍后重试')); // the native HUD on macOS
    return;
  }
  // The device confirms through its next report; stop waiting after a while
  // so the buttons come back if it never does.
  Future.delayed(
      const Duration(seconds: 12), () => pending._set(device, session, false));
}
