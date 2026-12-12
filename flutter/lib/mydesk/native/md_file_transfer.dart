import 'dart:async';
import 'dart:io' show Platform;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';

import '../i18n/i18n.dart';
import '../remote/local_drop.dart';
import '../remote/session_state.dart' show myDeskDeviceName;
import 'md_coalesced_callback.dart';
import 'md_native.dart' show mdNativeAvailable;

const _channel = MethodChannel('mydesk/file_transfer');
const _option = 'md-native-file-transfer';
const _winOption = 'md-native-file-transfer-win';

bool _mdNativeFileTransferEnabled() {
  if (bind.mainGetLocalOption(key: _option) == 'N') return false;
  if (isWindows) {
    return mdNativeAvailable &&
        !kUseCompatibleUiMode &&
        bind.mainGetLocalOption(key: _winOption) != 'N';
  }
  return isMacOS && mdNativeAvailable;
}

class MdFileTransferRoutes {
  static const launchKey = 'mdNativeFileTransfer';
  final windows = <int>[];
  final _opening = <String, Future<int?>>{};
  final _peers = <String, int>{};

  Future<int?> open(
      String peer, List<int> legacy, Future<int> Function() create) {
    return _opening.putIfAbsent(peer, () async {
      try {
        final existing = _peers[peer];
        if (existing != null) {
          if ((await DesktopMultiWindow.getAllSubWindowIds())
              .contains(existing)) {
            await windowOnTop(existing);
            return existing;
          }
          _peers.remove(peer);
          windows.remove(existing);
        }
        // Shared switch md-native-file-transfer!=N; Windows additionally
        // is on unless md-native-file-transfer-win=N or md-native-shell=N.
        if (!_mdNativeFileTransferEnabled() ||
            await _channel.invokeMethod<bool>('available') != true) {
          return null;
        }
        for (final id in legacy.toList()) {
          try {
            if (await DesktopMultiWindow.invokeMethod(
                    id, kWindowEventActiveSession, peer) ==
                true) {
              return id;
            }
          } on PlatformException catch (error) {
            debugPrint('File transfer window $id: $error');
          }
        }
        final id = await create();
        _peers[peer] = id;
        return id;
      } catch (error) {
        debugPrint('Native file transfer routing: $error');
        return null;
      } finally {
        _opening.remove(peer);
      }
    });
  }

  Future<void> prepareClose(int id) async {
    if (!windows.contains(id)) return;
    try {
      await DesktopMultiWindow.invokeMethod(
          id, 'mdFileTransferPrepareClose', null);
    } on PlatformException catch (error) {
      debugPrint('Closing file transfer window $id: $error');
    } finally {
      windows.remove(id);
      _peers.removeWhere((_, window) => window == id);
    }
  }
}

class MdFileTransferScreen extends StatefulWidget {
  const MdFileTransferScreen._(this.params, this.ffi);

  final Map<String, dynamic> params;
  final FFI ffi;

  static bool requested(Map<String, dynamic> params) =>
      params[MdFileTransferRoutes.launchKey] == true &&
      _mdNativeFileTransferEnabled();

  static Future<MdFileTransferScreen?> tryCreate(
      Map<String, dynamic> params) async {
    try {
      final ffi = FFI(null);
      final peer = params['id'] as String;
      final attached = await _channel.invokeMethod<bool>('attach', {
        'sessionID': ffi.sessionId.toString(),
        'title': getWindowNameWithId(peer),
        'localName':
            Platform.localHostname.replaceFirst(RegExp(r'\.local$'), ''),
        'remoteName': peer,
        'locale': switch (MdI18n.current) {
          MdLang.zhCN => 'zh-CN',
          MdLang.zhTW => 'zh-TW',
          MdLang.en => 'en-US',
        },
        'labels': {
          'local': tr('本机'),
          'remote': tr('远端'),
          'send': tr('发送'),
          'jobs': tr('传输列表'),
          'status': tr('状态'),
          'source': tr('发送路径'),
          'destination': tr('接收路径'),
          'name': translate('Name'),
          'size': translate('Size'),
          'modified': translate('Modified'),
          'home': translate('Home'),
          'back': translate('Back'),
          'up': translate('Parent directory'),
          'refresh': translate('Refresh File'),
          'hidden': translate('Show Hidden Files'),
          'drives': translate('This PC'),
          'cancel': translate('Cancel'),
          'resume': translate('Resume'),
          'connecting': translate('Connecting...'),
          'disconnected': translate('Disconnected'),
          'error': translate('Error'),
          'directoryReadError': tr('无法读取目录'),
          'sendError': MdI18n.current == MdLang.zhCN
              ? translate('Error')
              : tr('发送失败，请稍后重试'),
          'jobActionError': MdI18n.current == MdLang.zhCN
              ? translate('Error')
              : tr('操作失败'),
          'action': tr('操作'),
          'resumeAll': tr('全部开始'),
          'cancelAll': tr('全部取消'),
          'clearFinished': tr('清除完结任务'),
          'selected': tr('已选'),
          'items': tr('项'),
          'selectedCount': tr('已选 {0} 项'),
          'empty': tr('暂无文件'),
          'emptyJobs': tr('暂无传输任务'),
          'fileTransfer': tr('文件传输'),
          'waiting': tr('等待中'),
          'finished': tr('已完成'),
          'failed': tr('失败'),
          'minimize': translate('Minimize'),
          'maximize': translate('Maximize'),
          'restore': translate('Restore'),
          'close': translate('Close'),
          'selectAll': translate('Select All'),
        },
      });
      if (attached == true) return MdFileTransferScreen._(params, ffi);
    } catch (error) {
      debugPrint('Native file transfer initialization: $error');
    }
    return null;
  }

  static _MdFileTransferScreenState? _current;

  static bool closeCurrent(String? peer) {
    final current = _current;
    if (current == null || (peer != null && peer != current.peer)) return false;
    unawaited(current.closeWindow());
    return true;
  }

  @override
  State<MdFileTransferScreen> createState() => _MdFileTransferScreenState();
}

class _MdFileTransferScreenState extends State<MdFileTransferScreen>
    with MultiWindowListener {
  final _overlay = OverlayKeyState();
  final _wakeKey = UniqueKey();
  late final _FileTransferAdapter _adapter;
  bool _closing = false;

  String get peer => widget.params['id'] as String;
  int get _windowID => widget.params['windowId'] as int;

  @override
  void initState() {
    super.initState();
    MdFileTransferScreen._current = this;
    final ffi = widget.ffi;
    ffi.dialogManager.setOverlayState(_overlay);
    _adapter = _FileTransferAdapter(ffi, peer);
    DesktopMultiWindow.addListener(this);
    rustDeskWinManager.setMethodHandler((call, _) async {
      if (call.method == 'mdFileTransferPrepareClose' ||
          call.method == 'onDestroy') {
        await _shutdown();
      } else if (call.method == kWindowActionRebuild) {
        reloadCurrentWindow();
      }
      return null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _closing) return;
      final args = widget.params;
      ffi.start(peer,
          isFileTransfer: true,
          password: args['password'],
          loginMethod: args['loginMethod'] ?? '',
          isSharedPassword: args['isSharedPassword'],
          forceRelay: args['forceRelay'],
          connToken: args['connToken']);
      WakelockManager.enable(_wakeKey);
      ffi.dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => unawaited(closeWindow()));
    });
  }

  @override
  void onWindowClose() => unawaited(closeWindow(audit: true));

  Future<void> closeWindow({bool audit = false}) async {
    if (_closing) return;
    _closing = true;
    try {
      if (audit && await showConnEndAuditDialogCloseCanceled(ffi: widget.ffi)) {
        _closing = false;
        return;
      }
      await _shutdown();
      await saveWindowPosition(WindowType.FileTransfer,
          windowId: _windowID, flush: true);
    } catch (error) {
      debugPrint('Closing native file transfer: $error');
    }
    final window = WindowController.fromWindowId(_windowID);
    DesktopMultiWindow.removeListener(this);
    await window.setPreventClose(false);
    await window.close();
    await rustDeskWinManager.call(WindowType.Main, kWindowEventHide, {
      'id': _windowID,
    });
  }

  Future<void> _shutdown() {
    _closing = true;
    WakelockManager.disable(_wakeKey);
    return _adapter.close();
  }

  @override
  void dispose() {
    MdFileTransferScreen._current = null;
    DesktopMultiWindow.removeListener(this);
    unawaited(_shutdown());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor:
            isWindows ? const Color(0xfff2f4f8) : const Color(0xffededed),
        body: Overlay(key: _overlay.key),
      );
}

class _FileTransferAdapter {
  _FileTransferAdapter(this._ffi, this._peer) {
    _channel.setMethodCallHandler(_handle);
    _model.nativeReady = _onReady;
    _model.nativeRefresh = () => _publish('refresh');
    _model.nativeDisconnected = _disconnect;
    _model.nativeOverwrite = _overwrite;
    _ffi.dialogManager.onOverlayChanged = () => unawaited(
        _publish('showFlutter', {'show': _ffi.dialogManager.hasOverlays}));
    _ffi.ffiModel.addListener(_publishState);
    final projectJobs = MdCoalescedCallback(() {
      if (!_closed) unawaited(_publishJobs());
    });
    _jobs = ever<List<JobProgress>>(
        _model.jobController.jobTable, (_) => projectJobs.schedule());
    unawaited(_publishJobs());
  }

  final FFI _ffi;
  final String _peer;
  late final Worker _jobs;
  Future<void>? _closing;
  bool _closed = false;
  bool _ready = false;
  bool _loopStarted = false;
  int _generation = 0;
  List<Map<String, Object?>>? _lastJobs;

  FileModel get _model => _ffi.fileModel;
  String get _session => _ffi.sessionId.toString();
  bool get _allowed =>
      _ready &&
      !_closed &&
      !_ffi.closed &&
      _ffi.ffiModel.permissions['file'] != false;

  Future<void> _publish(String method,
      [Map<String, Object?> data = const {}, VoidCallback? onFailure]) async {
    try {
      await _channel
          .invokeMethod<void>(method, {'sessionID': _session, ...data});
    } catch (error) {
      onFailure?.call();
      debugPrint('Native file transfer $method: $error');
    }
  }

  void _publishState() {
    if (_closed) return;
    if (_ffi.ffiModel.permissions['file'] == false) {
      _model.fileFetcher.beginRemoteSession();
    }
    unawaited(_publish('state', {'connected': _ready, 'allowed': _allowed}));
  }

  Future<void> _onReady() async {
    if (_closed) return;
    final generation = ++_generation;
    if (!_loopStarted) {
      _loopStarted = true;
      await _model.evtLoop.onReady();
    }
    try {
      Future<Map<String, Object?>> pane(FileController controller) async {
        final side = controller.isLocal ? 'local' : 'remote';
        final home = controller.isLocal ? await bind.mainGetHomeDir() : '';
        final hidden = (await bind.sessionGetPeerOption(
                sessionId: _ffi.sessionId, name: '${side}_show_hidden'))
            .isNotEmpty;
        final saved = await bind.sessionGetPeerOption(
            sessionId: _ffi.sessionId, name: '${side}_dir');
        return {'home': home, 'path': saved, 'hidden': hidden};
      }

      final local = await pane(_model.localController);
      final remote = await pane(_model.remoteController);
      if (_closed || _ffi.closed || generation != _generation) return;
      final windows = _ffi.ffiModel.pi.platform == kPeerPlatformWindows;
      _model.localController.options.value.isWindows = isWindows;
      _model.remoteController.options.value.isWindows = windows;
      _ready = true;
      await _publish('ready', {
        'local': local,
        'remote': remote,
        'windows': windows,
        'localWindows': isWindows,
        'allowed': _allowed,
        'remoteName': myDeskDeviceName(_peer, _ffi),
      });
    } catch (error) {
      debugPrint('Native file transfer session setup: $error');
      _disconnect();
    }
  }

  void _disconnect() {
    if (_closed) return;
    ++_generation;
    _ready = false;
    _model.fileFetcher.beginRemoteSession();
    _publishState();
  }

  Future<Object?> _handle(MethodCall call) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    if (_closed || args['sessionID'] != _session) {
      throw PlatformException(code: 'closed');
    }
    switch (call.method) {
      case 'readLocalDirectory':
        return _readLocalDirectory(args);
      case 'readRemoteDirectory':
        return _readRemoteDirectory(args);
      case 'commitDirectory':
        final pane = args['local'] == true
            ? _model.localController
            : _model.remoteController;
        pane.directory.value = FileDirectory()..path = args['path'] as String;
        pane.options.value.showHidden = args['includeHidden'] as bool;
        return null;
      case 'sendFiles':
        await _sendFiles(args);
        return null;
      case 'clearFinished':
        _model.jobController.jobTable.removeWhere(
            (j) => j.state == JobState.done || j.state == JobState.error);
        return null;
      case 'cancel':
      case 'resume':
        final jobs = _model.jobController;
        final id = args['actionID'] as int;
        final index = jobs.getJob(id);
        if (!_allowed || index < 0) return null;
        final state = jobs.jobTable[index].state;
        if (call.method == 'resume' && state == JobState.paused) {
          jobs.resumeJob(id);
        } else if (call.method == 'cancel' &&
            (state == JobState.inProgress || state == JobState.none)) {
          final job = jobs.jobTable[index];
          await jobs.cancelJob(id);
          if (job.state == JobState.inProgress || job.state == JobState.none) {
            jobs.updateJobStatus(id, error: 'cancel', state: JobState.done);
          }
        }
        return null;
      default:
        throw MissingPluginException(call.method);
    }
  }

  String _resolvePath(Map<String, dynamic> args, bool windows) {
    final value = args['path'] as String;
    final current = args['current'] as String;
    if (args['navigation'] == 'parent') {
      if (current == '/') return '/';
      final parent = PathUtil.dirname(current, windows);
      return windows && parent == current ? '/' : parent;
    }
    if (args['navigation'] == 'entry') {
      if (windows && current == '/') return '$value\\';
      return PathUtil.join(current, value, windows);
    }
    if (windows && RegExp(r'^/?[a-zA-Z]:$').hasMatch(value)) {
      return '${value.replaceFirst('/', '')}\\';
    }
    if (windows && RegExp(r'^/[a-zA-Z]:').hasMatch(value)) {
      return value.substring(1);
    }
    return value;
  }

  Future<Map<String, Object?>> _readLocalDirectory(
      Map<String, dynamic> args) async {
    final request = args['requestID'] as String;
    final local = _model.localController;
    final windows = local.options.value.isWindows || isWindows;
    final hidden = args['includeHidden'] as bool;
    final target = _resolvePath(args, windows);
    try {
      if (target.isEmpty || target.contains('\u0000')) {
        throw StateError(tr('无法读取目录'));
      }
      final result =
          await _model.fileFetcher.fetchDirectory(target, true, hidden);
      if (_closed) {
        return {
          'sessionID': _session,
          'requestID': request,
          'error': translate('Disconnected'),
        };
      }
      return {
        'sessionID': _session,
        'requestID': request,
        'path': result.path,
        'entries': [
          for (final entry in result.entries)
            {
              'entry_type': entry.entryType,
              'name': entry.name,
              'size': entry.size,
              'modified_time': entry.modifiedTime,
            },
        ],
      };
    } catch (error) {
      debugPrint('Native local directory read: $error');
      return {
        'sessionID': _session,
        'requestID': request,
        'error': tr('无法读取目录'),
      };
    }
  }

  Future<Map<String, Object?>> _readRemoteDirectory(
      Map<String, dynamic> args) async {
    final request = args['requestID'] as String;
    final generation = _generation;
    final remote = _model.remoteController;
    final windows = remote.options.value.isWindows;
    final hidden = args['includeHidden'] as bool;
    try {
      if (!_allowed) {
        return {
          'sessionID': _session,
          'requestID': request,
          'error': translate('Disconnected'),
        };
      }
      final result = await _model.fileFetcher
          .fetchDirectory(_resolvePath(args, windows), false, hidden);
      if (!_allowed || generation != _generation) {
        return {
          'sessionID': _session,
          'requestID': request,
          'error': translate('Disconnected'),
        };
      }
      // Swift only commits the result for its current request. Send and close
      // use the committed directory, never an earlier in-flight read.
      return {
        'sessionID': _session,
        'requestID': request,
        'path': result.path,
        'entries': [
          for (final entry in result.entries)
            {
              'entry_type': entry.entryType,
              'name': entry.name,
              'size': entry.size,
              'modified_time': entry.modifiedTime,
            },
        ],
      };
    } catch (error) {
      debugPrint('Native remote directory read: $error');
      return {
        'sessionID': _session,
        'requestID': request,
        'error': !_allowed || generation != _generation
            ? translate('Disconnected')
            : tr('无法读取目录'),
      };
    }
  }

  Future<void> _sendFiles(Map<String, dynamic> args) async {
    if (!_allowed) throw PlatformException(code: 'disconnected');
    final local = args['local'] as bool;
    final entries = args['entries'] as List;
    if (local && entries.isNotEmpty && entries.first['dropPath'] is String) {
      return uploadLocalDrop(
          _model, entries.map((row) => row['dropPath'] as String));
    }
    final source = local ? _model.localController : _model.remoteController;
    final target = local ? _model.remoteController : _model.localController;
    final items = SelectedItems(isLocal: local);
    for (final row in entries) {
      final name = row['name'] as String;
      final type = row['entry_type'] as int;
      if (type == 3 ||
          name == '.' ||
          name == '..' ||
          !PathUtil.validName(name, source.options.value.isWindows)) {
        continue;
      }
      items.add(Entry()
        ..name = name
        ..entryType = type
        ..path = PathUtil.join(
            source.directory.value.path, name, source.options.value.isWindows));
    }
    if (source.directory.value.path.isNotEmpty &&
        target.directory.value.path.isNotEmpty &&
        !(source.options.value.isWindows &&
            source.directory.value.path == '/') &&
        !(target.options.value.isWindows &&
            target.directory.value.path == '/')) {
      await source.sendFiles(items, target.directoryData());
    }
  }

  Future<void> _publishJobs() => _publishJobSnapshot({
        'rows': [
          for (final job in _model.jobController.jobTable.reversed)
            {
              'actionID': job.id,
              'download': job.isRemoteToLocal,
              'name': job.fileName.isEmpty ? job.jobName : job.fileName,
              'source': job.jobName,
              'destination': job.isRemoteToLocal || job.remote.isEmpty
                  ? job.to
                  : job.remote,
              'size': job.totalSize > 0
                  ? readableFileSize(job.totalSize.toDouble())
                  : '',
              'status': switch (job.state) {
                JobState.paused => tr('已暂停'),
                JobState.inProgress =>
                  '${job.percentText} ${readableFileSize(job.speed)}/s',
                _ => job.display(),
              },
              'percent': job.percent.clamp(0.0, 1.0),
              'state': job.state.name,
              'resume': job.state == JobState.paused,
              'cancel': job.state == JobState.none ||
                  job.state == JobState.inProgress,
            },
        ],
      });

  Future<void> _publishJobSnapshot(
      Map<String, List<Map<String, Object?>>> snapshot) async {
    final rows = snapshot['rows']!;
    if (isWindows || isMacOS) {
      final previous = _lastJobs;
      if (previous != null && previous.length == rows.length) {
        var index = 0;
        while (index < rows.length && mapEquals(previous[index], rows[index])) {
          index++;
        }
        if (index == rows.length) return;
      }
      _lastJobs = rows;
    }
    await _publish('jobs', snapshot, () {
      if (identical(_lastJobs, rows)) _lastJobs = null;
    });
  }

  Future<({bool? decision, bool remember, bool dismissed})?> _overwrite(
      Map<String, dynamic> event) async {
    if (!_allowed) return (decision: null, remember: false, dismissed: true);
    try {
      final answer =
          await _channel.invokeMapMethod<String, dynamic>('overwrite', {
        'sessionID': _session,
        'actionID': event['id'],
        'fileIndex': event['file_num'],
        'upload': event['is_upload'] == 'true',
        'title': translate('Overwrite'),
        'message': [
          translate('This file exists, skip or overwrite this file?'),
          event['read_path'],
          if (event['is_identical'] == 'true') translate('identical_file_tip'),
        ].join('\n'),
        'buttons': [
          translate('Overwrite'),
          translate('Skip'),
          translate('Cancel')
        ],
        'checkbox': translate('Do this for all conflicts'),
      });
      if (answer == null) return null;
      final button = answer['button'];
      return (
        decision: button == 0
            ? true
            : button == 1
                ? null
                : false,
        remember: answer['checked'] == true,
        dismissed: button == -1 || !_allowed,
      );
    } catch (error) {
      debugPrint('Native overwrite prompt: $error');
      return null;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _jobs.dispose();
    _ffi.ffiModel.removeListener(_publishState);
    _ffi.dialogManager.onOverlayChanged = null;
    _model.fileFetcher.beginRemoteSession();
    _model.jobController.clear();
    _model.evtLoop.clear();
    await _publish('detach');
    try {
      if (_loopStarted) {
        await _model.close();
      }
    } finally {
      _ffi.dialogManager.dismissAll();
      await _ffi.close();
    }
  }
}
