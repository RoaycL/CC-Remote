import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart'
    show gFFI, isTcpTunnelingMenuHidden, isWindows;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../devices.dart';
import '../devices/device_actions.dart';
import '../devices/device_groups.dart' show isThisDevice;
import '../i18n/i18n.dart';
import '../native/md_shell.dart' show MdShell, mdRemoteBlocked;

class MdPortForwardHome {
  static bool get available =>
      (isWindows || MdShell.swiftUIPages) &&
      !bind.isIncomingOnly() &&
      !isTcpTunnelingMenuHidden();

  static final _peerId = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _decimalPort = RegExp(r'^[0-9]{1,5}$');

  static Map<String, Peer> get peers {
    final devices = MdDevices.instance;
    if (!available || devices.nativeSignedInScope == null) return {};
    return {
      for (final peer in devices.nativeOwnedDevices)
        if (_peerId.hasMatch(peer.id) && !isThisDevice(peer)) peer.id: peer,
    };
  }

  static bool _canCreate(Peer peer) =>
      peer.platform.trim().isNotEmpty &&
      MdDeviceActions.instance.isEnabled(peer, MdTool.portForward);

  static int? _port(String text) {
    final trimmed = text.trim();
    if (!_decimalPort.hasMatch(trimmed)) return null;
    final port = int.parse(trimmed);
    return port > 0 && port <= 65535 ? port : null;
  }

  ({String account, Object visit})? _scope;
  int _revision = 0;
  String _rulesKey = '';
  Map<(String, int), Map<String, Object?>> _rules = {};
  Map<String, Object>? _form;
  bool _busy = false;
  String? _error;
  String? _notice;

  void leave() {
    if (_scope == null) return;
    _scope = null;
    _revision++;
    _rulesKey = '';
    _rules = {};
    _form = null;
    _busy = false;
    _error = null;
    _notice = null;
  }

  Map<String, Object?> report(String scope, Map raw) {
    if (scope != _scope?.account) {
      leave();
      _scope = (account: scope, visit: Object());
      _revision++;
    }
    final devices = peers;
    final rules = <(String, int), Map<String, Object?>>{};
    for (final row in (raw['rules'] as List? ?? const [])) {
      if (row
          case {
            'peerId': final String id,
            'localPort': final int port,
            'remotePort': final int remotePort,
            'remoteHost': final String host,
            'name': final String name,
          } when devices.containsKey(id)) {
        final peer = devices[id]!;
        rules[(id, port)] = {
          'peerId': id,
          'peerName': mdDisplayName(peer),
          'name': name,
          'localPort': port,
          'localAddress': '127.0.0.1:$port',
          'remoteHost': host,
          'remotePort': remotePort,
          'canOpenSession': _canCreate(peer),
        };
      }
    }
    final ruleKey = jsonEncode(rules.values.toList());
    if (ruleKey != _rulesKey) {
      _revision++;
      _rulesKey = ruleKey;
      _rules = rules;
    }
    return {
      'kind': 'portForward',
      'revision': _revision,
      if (MdShell.swiftUIPages) 'swiftUI': true,
      'devices': [
        for (final peer in devices.values)
          {
            'id': peer.id,
            'name': mdDisplayName(peer),
            'online': peer.online,
            'selectable': _canCreate(peer),
          },
      ],
      'rules': _rules.values.toList(),
      'form': _form,
      'busy': _busy,
      if (_error != null) 'error': _error,
      if (_notice != null) 'notice': _notice,
      'labels': _labels,
    };
  }

  Future<void> event(
    BuildContext context,
    String id,
    Map value, {
    required String scope,
    required bool Function() current,
    required VoidCallback changed,
    required Future<Object?> Function(Map<String, Object?>) command,
  }) async {
    if (_busy ||
        _scope?.account != scope ||
        value['revision'] != _revision ||
        !available ||
        !current()) {
      return;
    }
    final devices = peers;
    if (id == 'new' && _form == null) {
      final selected = devices.values.where(_canCreate).firstOrNull;
      _form = {
        'id': ++_revision,
        'peerId': selected?.id ?? '',
        'localPort': '',
        'remotePort': '',
        'name': '',
      };
    } else if (id == 'cancel' && _form != null) {
      _form = null;
      _revision++;
    } else if (id == 'refresh') {
      MdDevices.instance.refresh();
    } else if (id == 'create' && _form != null) {
      await _create(value, devices, current, changed, command);
      return;
    } else if (value
        case {'peerId': final String peerId, 'localPort': final int port}) {
      final rule = _rules[(peerId, port)];
      final peer = devices[peerId];
      if (rule == null || peer == null) return;
      switch (id) {
        case 'copy':
          try {
            await Clipboard.setData(
                ClipboardData(text: rule['localAddress'] as String));
            if (!current()) return;
            _error = null;
            _notice = _text('地址已复制', '位址已複製', 'Address copied');
          } catch (_) {
            if (!current()) return;
            _notice = null;
            _error = _text('无法复制地址', '無法複製位址', 'Could not copy the address');
          }
          changed();
          return;
        case 'openSession':
          if (_canCreate(peer)) {
            await MdDeviceActions.instance
                .run(context, peer, MdTool.portForward);
          }
          return;
        case 'delete':
          await _edit(
            {
              'op': 'delete',
              'peerId': peerId,
              'localPort': port,
              'remoteHost': rule['remoteHost'],
              'remotePort': rule['remotePort'],
            },
            () => current() && peers.containsKey(peerId),
            changed,
            command,
          );
          return;
        default:
          return;
      }
    } else {
      return;
    }
    _error = null;
    _notice = null;
    changed();
  }

  Future<void> _create(
    Map value,
    Map<String, Peer> devices,
    bool Function() current,
    VoidCallback changed,
    Future<Object?> Function(Map<String, Object?>) command,
  ) async {
    if (value
        case {
          'peerId': final String peerId,
          'localPort': final String localText,
          'remotePort': final String remoteText,
          'name': final String name,
          'protocol': final String protocol,
        }) {
      _form = {
        'id': _form!['id']!,
        'peerId': peerId,
        'localPort': localText,
        'remotePort': remoteText,
        'name': name,
      };
      _notice = null;
      final local = _port(localText);
      final remote = _port(remoteText);
      final peer = devices[peerId];
      final trimmed = name.trim();
      if (protocol != 'tcp') {
        _error = _labels['udp'];
      } else if (peer == null || !_canCreate(peer)) {
        _error = _labels['chooseDevice'];
      } else if (local == null || remote == null) {
        _error = tr('请输入 1-65535 之间的端口');
      } else if (trimmed.runes.length > 64) {
        _error = _text('名称最多 64 个字符', '名稱最多 64 個字元',
            'Use up to 64 characters for the name');
      } else {
        await _edit(
          {
            'op': 'create',
            'peerId': peerId,
            'platform': peer.platform,
            'localPort': local,
            'remotePort': remote,
            'name': trimmed,
          },
          () {
            final latest = peers[peerId];
            return current() && latest != null && _canCreate(latest);
          },
          changed,
          command,
        );
        return;
      }
      changed();
    }
  }

  Future<void> _edit(
    Map<String, Object?> input,
    bool Function() current,
    VoidCallback changed,
    Future<Object?> Function(Map<String, Object?>) command,
  ) async {
    final scope = _scope;
    if (scope == null) return;
    final creating = input['op'] == 'create';
    _busy = true;
    _error = null;
    _notice = null;
    changed();
    try {
      if (await mdRemoteBlocked()) {
        if (_scope == scope) {
          _error =
              _text('当前无法修改规则', '目前無法修改規則', 'Rule changes are unavailable');
        }
        return;
      }
      if (_scope != scope || !current()) {
        if (creating && scope == _scope) _error = _labels['chooseDevice'];
        return;
      }
      final reply = await command({...input, 'scope': scope.account});
      if (_scope != scope) return;
      if (reply is! Map || reply['ok'] != true) {
        _error = switch (reply is Map ? reply['error'] : null) {
          'duplicate' || 'bind' => tr('本地端口已被占用'),
          'stale' => _text('规则已变更，请刷新后重试', '規則已變更，請重新整理後再試',
              'The rule changed. Refresh and try again.'),
          _ => _writeError(creating),
        };
      } else {
        if (creating) _form = null;
        _notice = creating
            ? _text('规则已保存', '規則已儲存', 'Rule saved')
            : _text('规则已删除', '規則已刪除', 'Rule deleted');
      }
    } catch (_) {
      if (_scope == scope) _error = _writeError(creating);
    } finally {
      if (_scope == scope) {
        _busy = false;
        _revision++;
        changed();
      }
    }
  }

  static String _writeError(bool creating) => creating
      ? _text('无法保存规则', '無法儲存規則', 'Could not save the rule')
      : _text('无法删除规则', '無法刪除規則', 'Could not delete the rule');

  static String _text(String zh, String tw, String en) =>
      switch (MdI18n.current) {
        MdLang.zhCN => zh,
        MdLang.zhTW => tw,
        MdLang.en => en,
      };

  static Map<String, String> get _labels => {
        'title': tr('端口映射'),
        'description': _text('把远程电脑上的服务接到本机端口', '把遠端電腦上的服務接到本機連接埠',
            'Access a service on a remote computer through a local port'),
        'new': _text('新建映射', '新增對映', 'New mapping'),
        'formTitle': _text('新建端口映射', '新增埠對映', 'New port mapping'),
        'device': tr('远程设备'),
        'localPort': _text('本机端口', '本機連接埠', 'Local port'),
        'remotePort': _text('远程端口', '遠端連接埠', 'Remote port'),
        'protocol': _text('协议', '通訊協定', 'Protocol'),
        'udp': _text('UDP 暂不可用', 'UDP 目前無法使用', 'UDP unavailable'),
        'name': tr('名称'),
        'optional': tr('选填'),
        'cancel': tr('取消'),
        'create': tr('创建'),
        'copy': _text('复制地址', '複製位址', 'Copy address'),
        'openSession': _text('打开会话', '開啟工作階段', 'Open session'),
        'delete': tr('删除'),
        'refresh': tr('刷新'),
        'empty': tr('暂无映射规则'),
        'chooseDevice': _text(
            '请选择在线的远程电脑', '請選擇線上的遠端電腦', 'Choose an online remote computer'),
        'noDevices': gFFI.userModel.isLogin
            ? _text('暂无账户设备', '目前沒有帳戶裝置', 'No account devices')
            : _text('登录后可选择账户设备', '登入後可選擇帳戶裝置',
                'Sign in to choose an account device'),
        'hint': _text('打开设备会话可使用已保存的规则。', '開啟裝置工作階段即可使用已儲存的規則。',
            'Open a device session to use saved mappings.'),
      };
}
