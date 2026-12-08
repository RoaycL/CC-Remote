import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../models/platform_model.dart';
import '../../models/server_model.dart';
import '../brand.dart';
import '../i18n/i18n.dart';

/// Server option behind 「被控时拖拽文件显示发送浮窗」 (on unless 'N').
const mdDragOverlayKey = 'md-drag-overlay';

/// UU 「被控时拖拽文件显示发送浮窗」, connection-manager side: the native
/// panel (macOS MdDragOverlay.swift, Windows md_drag_overlay.cpp) watches
/// file drags and asks here to send; this keeps it told which controllers
/// may receive files and offers the dropped files to the chosen one, which
/// pulls them into its Downloads folder.
class MdDragOverlay {
  MdDragOverlay._(this._model);

  static MdDragOverlay? _instance;
  static const _channel = MethodChannel('mydesk/drag_overlay');

  final ServerModel _model;
  bool _enabled = true;
  String _sent = '';

  static void start(ServerModel model) {
    if (!(Platform.isMacOS || Platform.isWindows) || _instance != null) return;
    final overlay = _instance = MdDragOverlay._(model);
    _channel.setMethodCallHandler(overlay._handle);
    model.addListener(overlay._sync);
    overlay._sync();
    overlay._readOption();
    // The switch lives in the main window's settings (another process).
    Timer.periodic(const Duration(seconds: 5), (_) => overlay._readOption());
  }

  static bool _accepts(Client c) =>
      c.authorized && !c.disconnected && c.file && c.type_() == ClientType.remote;

  Future<void> _readOption() async {
    final value = await bind.cmGetConfig(name: mdDragOverlayKey);
    final enabled = value != 'N';
    if (enabled == _enabled) return;
    _enabled = enabled;
    _sync();
  }

  void _sync() {
    final seen = <String>{};
    final targets = [
      for (final c in _model.clients)
        if (_accepts(c) && seen.add(c.peerId))
          {'conn': c.id, 'name': c.name.isNotEmpty ? c.name : c.peerId},
    ];
    final args = {
      'enabled': _enabled && targets.isNotEmpty,
      'targets': targets,
      'strings': {
        'app': mdAppName,
        'compact': tr('把文件拖到这儿，即可发送给主控端'),
        'ready': tr('拖拽到此处直接发送给主控端'),
        'hint': tr('可前往[设置]-[常规]关闭此功能'),
        'sendTo': tr('发送到主控端'),
        'summary': tr('{0} 等 {1} 项'),
        'file': tr('文件'),
        'destination': tr('发送到 {0}'),
        'path': tr('存放路径：主控端的「下载」文件夹'),
        'cancel': tr('取消'),
        'send': tr('发送'),
        'sending': tr('正在发送'),
        'failed': tr('发送失败，请重试'),
      },
    };
    final signature = jsonEncode(args);
    if (signature == _sent) return;
    _sent = signature;
    _channel.invokeMethod('configure', args).catchError((_) => null);
  }

  Future<Object?> _handle(MethodCall call) async {
    if (call.method != 'send') return null;
    final args = call.arguments;
    if (args is! Map) return false;
    final conn = args['conn'];
    final paths = (args['paths'] as List?)?.whereType<String>().toList() ?? [];
    final target =
        _model.clients.where((c) => c.id == conn && _accepts(c)).firstOrNull;
    if (target == null || paths.isEmpty) return false;
    final files = <Map<String, Object>>[];
    for (final path in paths) {
      if (path.isEmpty) continue;
      final dir = FileSystemEntity.isDirectorySync(path);
      var size = 0;
      if (!dir) {
        try {
          size = File(path).lengthSync();
        } catch (_) {
          continue;
        }
      }
      files.add({
        'path': path,
        'name': path.split(RegExp(r'[\\/]')).lastWhere((p) => p.isNotEmpty,
            orElse: () => path),
        'dir': dir,
        'size': size,
      });
    }
    if (files.isEmpty) return false;
    await bind.mainSetCommon(
        key: 'md-file-offer',
        value: jsonEncode({'conn': target.id, 'files': files}));
    return true;
  }
}
