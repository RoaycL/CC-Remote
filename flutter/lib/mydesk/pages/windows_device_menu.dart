import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show gFFI, isWindows, showToast;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/utils/multi_window_manager.dart' show rustDeskWinManager;

import '../account/native_account_data.dart';
import '../devices.dart';
import '../devices/device_actions.dart' show MdTool;
import '../devices/device_groups.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart' show mdNativeAlert;
import '../native/md_shell.dart' show mdRemoteBlocked;
import '../widgets/device_sheets.dart';
import '../widgets/incoming_banner.dart'
    show MdIncomingCoreInputs, MdIncomingNative, MdIncomingState;
import '../widgets/top_bar.dart' show mdPeerMenuItems, mdPeerMenuRun;

typedef _MenuRows = List<Map<String, Object?>>;
typedef _Account = ({String scope, String? legacyToken});

class MdWindowsDeviceMenu {
  static int _lastRevision = 0;
  int _revision = 0;
  _Account? _account;
  String? _serialized;
  Map<String, _MenuRows> _peers = const {};
  String? _incomingKey;
  Map<String, Object?>? _incoming;

  static const _tools = [
    MdTool.fileTransfer,
    MdTool.viewOnly,
    MdTool.terminal,
    MdTool.terminalAdmin,
    MdTool.portForward,
    MdTool.viewCamera,
  ];
  static const _power = [MdTool.restart, MdTool.shutdown];

  static _Account get _liveAccount {
    final scope = MdNativeAccountData.scope;
    return scope.isNotEmpty
        ? (scope: scope, legacyToken: null)
        : (
            scope: gFFI.userModel.userName.value,
            legacyToken: bind.mainGetLocalOption(key: 'access_token'),
          );
  }

  static bool _visible(Peer peer) =>
      peer.id.isNotEmpty &&
      !isThisDevice(peer) &&
      !MdDevicePrefs.instance.isGroupCollapsed(mdKindOf(peer));

  static _MenuRows _rows(Peer peer) {
    const divider = {'t': 'sep'};
    Map<String, Object?> heading(String label) => {'t': 'heading', 'label': label};
    Map<String, Object?> tool(MdTool tool) {
      final enabled = mdToolEnabled(peer, tool);
      return {
        'id': tool.name,
        'label': mdToolLabel(tool),
        'enabled': enabled,
        if (!enabled) 'subtitle': mdToolDisabledHint(peer, tool),
      };
    }

    final tools = _tools.where((tool) => mdToolVisible(peer, tool)).map(tool).toList();
    final power = _power.where((tool) => mdToolVisible(peer, tool)).map(tool).toList();
    final actions = {
      for (final row in mdPeerMenuItems(peer))
        if (row.value != null) row.value!: row,
    };
    Map<String, Object?> action(String id) => {
          'id': id,
          'label': actions[id]!.label,
          'enabled': actions[id]!.enabled,
          if (id == 'delete') 'danger': true,
        };

    return [
      if (tools.isNotEmpty) ...[heading(tr('工具')), ...tools, divider],
      if (power.isNotEmpty) ...[heading(tr('电源')), ...power, divider],
      heading(tr('这台设备')),
      action('rename'),
      action('info'),
      if (actions.containsKey('os-password')) action('os-password'),
      action('fav'),
      action('copy'),
      if (mdToolVisible(peer, MdTool.createShortcut)) tool(MdTool.createShortcut),
      divider,
      action('delete'),
    ];
  }

  void leave() {
    _account = null;
    _serialized = null;
    _peers = const {};
    _incomingKey = null;
    _incoming = null;
  }

  static String _incomingIdentity(MdIncomingState state) => jsonEncode([
        state.nativeServerInstance,
        state.nativeInputs(expanded: false, windows: true),
      ]);

  void _updateIncoming(MdIncomingState state) {
    if (state.count == 0 || state.expanded) {
      _incomingKey = null;
      _incoming = null;
      return;
    }
    final key = _incomingIdentity(state);
    if (key == _incomingKey) return;
    final page = state.nativePage();
    final now = DateTime.now();
    final clock = state.nativeClock(now);
    final seconds = clock['rows'] as List<int>;
    final rows = (page['sessions'] as List).cast<Map<String, Object?>>();
    final self = MdDevices.instance.selfPeer();
    _incomingKey = key;
    _incoming = {
      'revision': ++_lastRevision,
      'count': state.count,
      'name': self == null ? tr('本机') : mdDisplayName(self),
      'busy': page['busy'],
      'notice': page['notice'],
      'rows': [
        for (final (index, row) in rows.indexed)
          {
            ...row,
            'connectedAt': now.millisecondsSinceEpoch -
                1000 *
                    (index < seconds.length
                        ? seconds[index]
                        : clock['elapsed'] as int),
          },
      ],
    };
  }

  Map<String, Object>? report({required bool active}) {
    if (!isWindows || !active || bind.isIncomingOnly()) {
      leave();
      return null;
    }
    final account = _liveAccount;
    final peers = {
      for (final peer in MdDevices.instance.all)
        if (_visible(peer)) peer.id: _rows(peer),
    };
    final serialized = jsonEncode(peers);
    if (_account != account || _serialized != serialized) {
      _account = account;
      _serialized = serialized;
      _peers = peers;
      _revision = ++_lastRevision;
    }
    _updateIncoming(MdIncomingState.instance);
    return {
      'revision': _revision,
      'peers': _peers,
      if (_incoming case final incoming?) 'incoming': incoming,
    };
  }

  Future<void> _runIncoming(
    BuildContext context,
    Map<dynamic, dynamic> event,
    bool Function() current,
  ) async {
    final state = MdIncomingState.instance;
    final snapshot = _incoming;
    final value = event['sessionId'];
    if (snapshot == null ||
        snapshot['revision'] != event['revision'] ||
        snapshot['busy'] == true ||
        (value != null && value is! int)) {
      return;
    }
    final rows = (snapshot['rows'] as List).cast<Map<String, Object?>>();
    if (!rows.any((row) =>
        row['disconnect'] != null && (value == null || row['id'] == value))) {
      return;
    }
    bool valid() =>
        context.mounted &&
        current() &&
        identical(snapshot, _incoming) &&
        !state.expanded &&
        _incomingKey == _incomingIdentity(state);
    if (!valid()) return;
    await state.nativeEvent(
      value == null ? 'disconnectAll' : 'disconnect',
      value,
      () async => await mdRemoteBlocked() || !valid(),
    );
  }

  Future<void> run(
    BuildContext context,
    Object? event,
    bool Function() current,
    VoidCallback changed,
  ) async {
    if (isWindows && event is Map && event['action'] == 'disconnectIncoming') {
      await _runIncoming(context, event, current);
      return;
    }
    if (!isWindows ||
        event is! Map ||
        event['revision'] != _revision ||
        event['peer'] is! String ||
        event['action'] is! String) {
      return;
    }
    final id = event['peer'] as String;
    final action = event['action'] as String;
    final revision = _revision;
    final account = _account;
    final shown = _peers[id]?.where((row) => row['id'] == action).firstOrNull;
    if (account == null || shown?['enabled'] != true) return;

    Peer? target() {
      if (!context.mounted ||
          !current() ||
          _revision != revision ||
          _account != account ||
          _liveAccount != account ||
          bind.isIncomingOnly()) {
        return null;
      }
      final peer = MdDevices.instance.byId(id);
      if (peer == null || !_visible(peer)) return null;
      final live = _rows(peer).where((row) => row['id'] == action).firstOrNull;
      return mapEquals(shown, live) ? peer : null;
    }

    if (target() == null || await mdRemoteBlocked()) return;
    var peer = target();
    if (peer == null) return;
    final tool = [..._tools, ..._power, MdTool.createShortcut]
        .where((tool) => tool.name == action)
        .firstOrNull;
    try {
      if (tool == MdTool.viewOnly) {
        final remoteId = await bind.mainHandleRelayId(id: id.replaceAll(' ', ''));
        if (remoteId.isEmpty || target() == null) return;
        final found = await rustDeskWinManager.enableDeviceMenuViewOnly(remoteId, () => target() != null);
        peer = target();
        if (peer == null) return;
        if (found != null) {
          if (!found) showToast(mdToolDisabledHint(peer, MdTool.viewOnly));
          return;
        }
      }
      if (tool != null) {
        await mdRunTool(context, peer, tool);
      } else {
        await mdPeerMenuRun(context, peer, action, null);
      }
      if (context.mounted) changed();
    } catch (error) {
      if (!context.mounted) return;
      await mdNativeAlert(
        title: tr('操作失败'),
        message: error.toString(),
        buttons: [tr('确定')],
        style: 'warning',
      );
    }
  }
}
