import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../consts.dart';
import '../../desktop/pages/terminal_page.dart';
import '../../desktop/widgets/tabbar_widget.dart';
import '../../models/terminal_model.dart';
import '../i18n/i18n.dart';

class MdTerminalBridge {
  MdTerminalBridge(this._tabs, {required bool Function(String) isBlocked})
      : _isBlocked = isBlocked;

  static const _channel = MethodChannel('mydesk/terminal');
  final DesktopTabController _tabs;
  final bool Function(String) _isBlocked;
  StreamSubscription<DesktopTabState>? _tabChanges;
  TerminalModel? _observed;
  String? _lastSnapshot;
  bool _attached = false;
  bool _disposed = false;

  Future<bool> attach() async {
    _channel.setMethodCallHandler(_handleAction);
    final snapshot = _snapshot(_selected());
    final attached = await _call<bool>('attach', snapshot) == true;
    if (_disposed) {
      if (attached) await _call<void>('detach');
      return false;
    }
    if (!attached) {
      _channel.setMethodCallHandler(null);
      return false;
    }

    _attached = true;
    _lastSnapshot = jsonEncode(snapshot);
    _tabChanges = _tabs.state.listen((_) => refresh());
    refresh();
    return true;
  }

  void refresh() {
    if (!_attached || _disposed) return;
    final page = _selected();
    final model = page?.terminalModel;
    if (model != _observed) {
      _stopObserving();
      _observed = model;
      model?.sessionStatus.addListener(refresh);
      model?.parent.ffiModel.addListener(refresh);
    }
    final snapshot = _snapshot(page);
    final encoded = jsonEncode(snapshot);
    if (encoded == _lastSnapshot) return;
    _lastSnapshot = encoded;
    unawaited(_call<void>('update', snapshot));
  }

  void dispose() {
    _disposed = true;
    _tabChanges?.cancel();
    _stopObserving();
    _channel.setMethodCallHandler(null);
    if (_attached) unawaited(_call<void>('detach'));
  }

  void _stopObserving() {
    _observed?.sessionStatus.removeListener(refresh);
    _observed?.parent.ffiModel.removeListener(refresh);
    _observed = null;
  }

  TerminalPage? _selected() {
    final state = _tabs.state.value;
    if (state.selected < 0 || state.selected >= state.tabs.length) return null;
    final page = state.selectedTabInfo.page;
    return page is TerminalPage ? page : null;
  }

  Map<String, Object> _snapshot(TerminalPage? page) {
    final model = page?.terminalModel;
    final peer = model?.parent.ffiModel.pi;
    final name = page?.peerAlias ?? '';
    final hostname = peer?.hostname ?? '';
    final device = name.isNotEmpty
        ? name
        : (hostname.isNotEmpty ? hostname : page?.id ?? '');
    final status = page == null || model?.parent.closed == true
        ? TerminalSessionStatus.unavailable
        : model?.sessionStatus.value ?? TerminalSessionStatus.connecting;
    final platform = peer?.platform ?? '';
    return {
      'tabKey': page?.tabKey ?? '',
      'title': device.isEmpty ? tr('终端') : tr('{0} 的终端', [device]),
      'status': status.name,
      'statusLabel': switch (status) {
        TerminalSessionStatus.connecting => tr('正在连接'),
        TerminalSessionStatus.connected => tr('已连接'),
        TerminalSessionStatus.unavailable => tr('终端不可用'),
      },
      'platform': platform,
      'canAct': model != null && status != TerminalSessionStatus.connecting,
      'canInsert': status == TerminalSessionStatus.connected,
      'commands': _commands(platform)
          .map((command) => {
                'id': command.id,
                'text': command.text,
                'description': tr(command.description),
              })
          .toList(),
      'labels': {
        'clear': tr('清屏'),
        'copyOutput': tr('复制输出'),
        'commonCommands': tr('常用命令'),
        'peer': tr('这台电脑'),
        'platform': tr('系统'),
        'inputHint': tr('点击命令填入终端，按 Enter 执行。'),
        'back': tr('返回'),
      },
    };
  }

  Future<bool> _handleAction(MethodCall call) async {
    final args = call.arguments;
    if (!_attached || _disposed || call.method != 'action' || args is! Map) {
      return false;
    }
    final page = _selected();
    final model = page?.terminalModel;
    if (page == null ||
        model == null ||
        args['tabKey'] != page.tabKey ||
        _isBlocked(page.tabKey) ||
        model.parent.dialogManager.hasDialogs ||
        model.sessionStatus.value == TerminalSessionStatus.connecting) {
      return false;
    }

    switch (args['action']) {
      case 'clear':
        model.clearDisplayBuffer();
        break;
      case 'copyOutput':
        final output = model.terminal.buffer.getText();
        if (output.trim().isEmpty) return false;
        try {
          await Clipboard.setData(ClipboardData(text: output));
        } on PlatformException catch (error) {
          debugPrint('Terminal output copy failed: ${error.code}');
          return false;
        }
        break;
      case 'insertCommand':
        final command = _commands(model.parent.ffiModel.pi.platform)
            .where((command) => command.id == args['commandId'])
            .firstOrNull;
        if (command == null ||
            model.parent.closed ||
            !model.terminalOpened ||
            model.sessionStatus.value != TerminalSessionStatus.connected) {
          return false;
        }
        await model.pasteText(command.text);
        break;
      default:
        return false;
    }

    if (!_disposed &&
        _selected()?.terminalModel == model &&
        !model.parent.dialogManager.hasDialogs &&
        !_isBlocked(page.tabKey)) {
      page.requestTerminalFocus();
      return true;
    }
    return false;
  }

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('Native terminal $method failed: ${error.code}');
      return null;
    }
  }
}

Iterable<({String id, String text, String description})> _commands(
    String platform) sync* {
  if (platform != kPeerPlatformWindows &&
      platform != kPeerPlatformLinux &&
      platform != kPeerPlatformMacOS) {
    return;
  }
  yield (id: 'gitStatus', text: 'git status', description: '查看 Git 工作区状态');
  if (platform == kPeerPlatformWindows) {
    yield (id: 'dir', text: 'dir', description: '列出当前目录内容');
    yield (id: 'ipConfig', text: 'ipconfig', description: '查看网络配置');
  } else {
    yield (id: 'ls', text: 'ls', description: '列出当前目录内容');
    yield (id: 'workingDirectory', text: 'pwd', description: '显示当前目录');
  }
}
