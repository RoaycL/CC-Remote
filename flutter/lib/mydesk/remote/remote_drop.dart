import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';

import '../../common.dart' show isWindows;
import '../../consts.dart';
import '../../models/file_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../i18n/i18n.dart';
import 'file_offer.dart';
import 'idle_pause.dart';
import 'session_state.dart' show myDeskDeviceName;

/// UU: drag files from this computer onto the remote screen to send them.
/// They land on the remote desktop. The transfer runs on its own file
/// transfer connection that reuses this session's login (conn token), so no
/// second password prompt and no file manager window.
class MdRemoteDrop extends StatefulWidget {
  const MdRemoteDrop({
    super.key,
    required this.ffi,
    required this.isSelected,
    required this.id,
    required this.child,
  });

  final FFI ffi;
  final bool Function() isSelected;
  final String id;
  final Widget child;

  @override
  State<MdRemoteDrop> createState() => _MdRemoteDropState();
}

class _MdRemoteDropState extends State<MdRemoteDrop> {
  bool _hover = false;
  _DropSender? _sender;
  StreamSubscription<(Object?, String)>? _offers;

  @override
  void initState() {
    super.initState();
    // UU 发送到主控端: the remote dropped files on its connection window.
    _offers = mdFileOffers.stream.listen((offer) {
      if (!identical(offer.$1, widget.ffi) || !mounted) return;
      final created = _sender == null;
      final sender = _sender ??= _DropSender(widget.ffi, widget.id);
      if (created) setState(() {});
      unawaited(sender.receive(offer.$2));
    });
  }

  bool get _enabled =>
      widget.isSelected() &&
      !widget.ffi.ffiModel.viewOnly &&
      widget.ffi.ffiModel.pi.isSet.isTrue &&
      !widget.id.contains('@'); // web / shared links have no file transfer

  @override
  void dispose() {
    _offers?.cancel();
    _sender?.close();
    super.dispose();
  }

  void _drop(DropDoneDetails details) {
    setState(() => _hover = false);
    if (!_enabled) return;
    final paths = details.files
        .map((f) => f.path)
        .where((p) => p.isNotEmpty)
        .toList(growable: false);
    if (paths.isEmpty) return;
    final created = _sender == null;
    final sender = _sender ??= _DropSender(widget.ffi, widget.id);
    if (created) setState(() {});
    unawaited(sender.send(paths));
  }

  @override
  Widget build(BuildContext context) {
    return DropTarget(
      onDragEntered: (_) {
        if (_enabled && widget.ffi.ffiModel.permissions['file'] != false) {
          setState(() => _hover = true);
        }
      },
      onDragExited: (_) => setState(() => _hover = false),
      onDragDone: _drop,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          MdIdlePause(ffi: widget.ffi, child: widget.child),
          if (_hover)
            Positioned.fill(
              child: IgnorePointer(
                child: _DropMask(
                    name: myDeskDeviceName(widget.id, widget.ffi)),
              ),
            ),
          if (_sender != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 72,
              child: Center(
                child: ValueListenableBuilder<_DropStatus?>(
                  valueListenable: _sender!.status,
                  builder: (context, status, _) => status == null
                      ? const SizedBox.shrink()
                      : _DropStatusCard(
                          status: status,
                          onClose: () => _sender?.status.value = null,
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _DropMask extends StatelessWidget {
  const _DropMask({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) => Container(
        color: const Color(0x66000000),
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 22),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [
              BoxShadow(color: Color(0x33000000), blurRadius: 24),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.upload_rounded,
                  size: 44, color: Color(0xff2f6bff)),
              const SizedBox(height: 10),
              Text(
                tr('松开鼠标，发送到「{0}」的桌面', [name]),
                style: const TextStyle(
                    fontSize: 14,
                    color: Color(0xff1f2329),
                    decoration: TextDecoration.none,
                    fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      );
}

enum _DropPhase { sending, done, failed }

class _DropStatus {
  const _DropStatus(this.phase, this.text, {this.progress, this.detail});

  final _DropPhase phase;
  final String text;
  final double? progress;
  final String? detail;
}

class _DropStatusCard extends StatelessWidget {
  const _DropStatusCard({required this.status, required this.onClose});

  final _DropStatus status;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final icon = switch (status.phase) {
      _DropPhase.sending => const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      _DropPhase.done => const Icon(Icons.check_circle,
          size: 18, color: Color(0xff1fb35a)),
      _DropPhase.failed =>
        const Icon(Icons.error, size: 18, color: Color(0xffe5484d)),
    };
    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(minWidth: 260, maxWidth: 420),
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(10),
          boxShadow: const [
            BoxShadow(color: Color(0x29000000), blurRadius: 16),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(status.text,
                          style: const TextStyle(
                              fontSize: 13, color: Color(0xff1f2329))),
                      if (status.detail != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(status.detail!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 12, color: Color(0xff8f959e))),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  onTap: onClose,
                  borderRadius: BorderRadius.circular(4),
                  child: const Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.close,
                        size: 14, color: Color(0xff8f959e)),
                  ),
                ),
              ],
            ),
            if (status.phase == _DropPhase.sending)
              Padding(
                padding: const EdgeInsets.only(top: 8, right: 6),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: status.progress,
                    minHeight: 3,
                    backgroundColor: const Color(0xffe8eaed),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One hidden file transfer connection per remote session, opened on the
/// first drop and closed a minute after the last transfer finished.
class _DropSender {
  _DropSender(this.parent, this.peerId);

  final FFI parent;
  final String peerId;
  final status = ValueNotifier<_DropStatus?>(null);

  FFI? _ft;
  Future<bool>? _connecting;
  Worker? _jobsWorker;
  final Set<int> _jobs = {};
  Timer? _idle;
  Timer? _hide;
  bool _closed = false;

  String get _name => myDeskDeviceName(peerId, parent);

  Future<void> send(List<String> paths) async {
    if (_closed) return;
    _idle?.cancel();
    _hide?.cancel();
    if (parent.ffiModel.permissions['file'] == false) {
      _show(_DropStatus(_DropPhase.failed, tr('无法进行文件传输'),
          detail: tr('对方未允许文件传输')));
      return;
    }
    if (_jobs.isEmpty) {
      status.value = _DropStatus(_DropPhase.sending,
          tr('正在发送 {0} 个文件', ['${paths.length}']));
    }
    final ok = await (_connecting ??= _connect());
    if (_closed) return;
    final ft = _ft;
    if (!ok || ft == null) {
      _connecting = null;
      _dropConnection();
      _show(_DropStatus(
          _DropPhase.failed, tr('文件拖放无响应，请重新连接后重试')));
      return;
    }
    final remote = ft.fileModel.remoteController;
    final windows = remote.options.value.isWindows;
    final desktop = PathUtil.join(remote.homePath, 'Desktop', windows);
    final taken = await _existingNames(ft, desktop, windows);
    if (_closed || _ft != ft) return;
    final items = SelectedItems(isLocal: true);
    for (final path in paths) {
      final isDir = FileSystemEntity.isDirectorySync(path);
      final base = PathUtil.split(path, isWindows).lastOrNull ?? '';
      if (base.isEmpty) continue;
      final name = _uniqueName(base, isDir, taken, windows);
      items.add(Entry()
        ..path = path
        ..name = name
        ..entryType = isDir ? 1 : 4
        ..size = isDir ? 0 : _size(path));
    }
    if (items.items.isEmpty) {
      _show(_DropStatus(_DropPhase.failed, tr('文件拖放失败，请重试')));
      return;
    }
    final jobs = ft.fileModel.jobController.jobTable;
    final before = jobs.map((j) => j.id).toSet();
    await ft.fileModel.localController.sendFiles(
      items,
      DirectoryData(
        FileDirectory()..path = desktop,
        DirectoryOptions(home: remote.homePath, isWindows: windows),
      ),
    );
    _jobs.addAll(jobs.map((j) => j.id).where((id) => !before.contains(id)));
    _update();
  }

  /// Pulls files the remote offered into this computer's Downloads folder.
  Future<void> receive(String offer) async {
    if (_closed) return;
    final List<Map<String, dynamic>> files;
    try {
      files = ((jsonDecode(offer) as Map)['files'] as List)
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .where((m) => m['path'] is String && m['name'] is String)
          .take(500)
          .toList();
    } catch (_) {
      return;
    }
    if (files.isEmpty) return;
    _idle?.cancel();
    _hide?.cancel();
    if (_jobs.isEmpty) {
      status.value = _DropStatus(_DropPhase.sending,
          tr('正在接收 {0} 个文件', ['${files.length}']));
    }
    final ok = await (_connecting ??= _connect());
    if (_closed) return;
    final ft = _ft;
    if (!ok || ft == null) {
      _connecting = null;
      _dropConnection();
      _show(_DropStatus(_DropPhase.failed, tr('文件接收失败，请重试')));
      return;
    }
    final dir = await _downloads();
    if (_closed || _ft != ft) return;
    final items = SelectedItems(isLocal: false);
    final taken = <String>{};
    for (final f in files) {
      final isDir = f['dir'] == true;
      var name = (f['name'] as String).split(RegExp(r'[\\/]')).last;
      if (name.isEmpty || name == '.' || name == '..') continue;
      name = _freeLocalName(dir, name, isDir, taken);
      items.add(Entry()
        ..path = f['path'] as String
        ..name = name
        ..entryType = isDir ? 1 : 4
        ..size = f['size'] is int ? f['size'] as int : 0);
    }
    if (items.items.isEmpty) return;
    final jobs = ft.fileModel.jobController.jobTable;
    final before = jobs.map((j) => j.id).toSet();
    await ft.fileModel.remoteController.sendFiles(
      items,
      DirectoryData(
        FileDirectory()..path = dir,
        DirectoryOptions(home: dir, isWindows: isWindows),
      ),
    );
    _jobs.addAll(jobs.map((j) => j.id).where((id) => !before.contains(id)));
    _update();
  }

  Future<String> _downloads() async {
    try {
      final d = await getDownloadsDirectory();
      if (d != null) return d.path;
    } catch (_) {}
    return PathUtil.join(await bind.mainGetHomeDir(), 'Downloads', isWindows);
  }

  String _freeLocalName(
      String dir, String name, bool isDir, Set<String> taken) {
    bool used(String n) {
      final path = PathUtil.join(dir, n, isWindows);
      return taken.contains(n.toLowerCase()) ||
          FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
    }

    final dot = isDir ? -1 : name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var candidate = name;
    for (var i = 1; used(candidate); i++) {
      candidate = '$stem ($i)$ext';
    }
    taken.add(candidate.toLowerCase());
    return candidate;
  }

  int _size(String path) {
    try {
      return File(path).lengthSync();
    } catch (_) {
      return 0;
    }
  }

  Future<Set<String>> _existingNames(
      FFI ft, String dir, bool windows) async {
    try {
      final fd = await ft.fileModel.fileFetcher
          .fetchDirectory(dir, false, true)
          .timeout(const Duration(seconds: 6));
      return fd.entries.map((e) => _key(e.name, windows)).toSet();
    } catch (_) {
      return {};
    }
  }

  // Windows and macOS file systems are case-insensitive by default.
  String _key(String name, bool windows) =>
      windows || parent.ffiModel.pi.platform == kPeerPlatformMacOS
          ? name.toLowerCase()
          : name;

  String _uniqueName(
      String name, bool isDir, Set<String> taken, bool windows) {
    var candidate = name;
    final dot = isDir ? -1 : name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var i = 1; taken.contains(_key(candidate, windows)); i++) {
      candidate = '$stem ($i)$ext';
    }
    taken.add(_key(candidate, windows));
    return candidate;
  }

  Future<bool> _connect() async {
    final token = bind.sessionGetConnToken(sessionId: parent.sessionId);
    final loginMethod = bind.sessionGetCommonSync(
            sessionId: parent.sessionId, key: 'login_method', param: '') ??
        '';
    final ft = FFI(null);
    _ft = ft;
    final ready = Completer<void>();
    ft.fileModel.nativeReady = () async {
      await ft.fileModel.evtLoop.onReady();
      ft.fileModel.localController.options.value.isWindows = isWindows;
      ft.fileModel.remoteController.options.value.isWindows =
          ft.ffiModel.pi.platform == kPeerPlatformWindows;
      if (!ready.isCompleted) ready.complete();
    };
    ft.fileModel.nativeDisconnected = () {
      if (_closed || _ft != ft) return;
      _connecting = null;
      for (final job in ft.fileModel.jobController.jobTable) {
        if (_jobs.contains(job.id) && job.state == JobState.inProgress) {
          job.state = JobState.error;
        }
      }
      _update();
      _dropConnection();
    };
    // Skip identical files; anything else got a free name above.
    ft.fileModel.nativeOverwrite = (evt) async =>
        (decision: null, remember: true, dismissed: false);
    ft.start(peerId,
        isFileTransfer: true,
        connToken: token,
        loginMethod: loginMethod);
    _jobsWorker = ever<List<JobProgress>>(
        ft.fileModel.jobController.jobTable, (_) => _update());
    try {
      await ready.future.timeout(const Duration(seconds: 20));
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (ft.fileModel.remoteController.homePath.isEmpty) {
        if (_closed || DateTime.now().isAfter(deadline)) return false;
        await Future.delayed(const Duration(milliseconds: 100));
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _update() {
    final ft = _ft;
    if (_closed || ft == null || _jobs.isEmpty) return;
    final jobs = ft.fileModel.jobController.jobTable
        .where((j) => _jobs.contains(j.id))
        .toList(growable: false);
    if (jobs.isEmpty) return;
    final running = jobs
        .where((j) =>
            j.state == JobState.inProgress ||
            j.state == JobState.none ||
            j.state == JobState.paused)
        .length;
    final incoming = jobs.every((j) => j.isRemoteToLocal);
    if (running > 0) {
      final total = jobs.fold<int>(0, (s, j) => s + j.totalSize);
      final done = jobs.fold<int>(0, (s, j) => s + j.finishedSize);
      status.value = _DropStatus(
        _DropPhase.sending,
        tr(incoming ? '正在接收 {0} 个文件' : '正在发送 {0} 个文件',
            ['${jobs.length}']),
        progress: total > 0 ? (done / total).clamp(0.0, 1.0) : null,
        detail: incoming
            ? tr('来自「{0}」', [_name])
            : tr('发送到「{0}」的桌面', [_name]),
      );
      return;
    }
    final failed = jobs
        .where((j) =>
            j.state == JobState.error || j.err == 'cancel' || j.err == 'skipped')
        .length;
    final ok = jobs.length - failed;
    _jobs.clear();
    _show(failed == 0
        ? _DropStatus(
            _DropPhase.done,
            tr(incoming ? '已接收 {0} 个文件' : '已发送 {0} 个文件', ['$ok']),
            detail: incoming
                ? tr('已保存到「下载」文件夹')
                : tr('已保存到「{0}」的桌面', [_name]))
        : _DropStatus(
            ok == 0 ? _DropPhase.failed : _DropPhase.done,
            tr(incoming ? '接收完成 {0} 个文件，失败 {1} 个' : '发送完成 {0} 个文件，失败 {1} 个',
                ['$ok', '$failed'])));
    _idle?.cancel();
    _idle = Timer(const Duration(minutes: 1), () {
      if (_jobs.isEmpty) {
        _connecting = null;
        _dropConnection();
      }
    });
  }

  void _show(_DropStatus value) {
    status.value = value;
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 5), () {
      if (identical(status.value, value)) status.value = null;
    });
  }

  void _dropConnection() {
    final ft = _ft;
    _ft = null;
    _jobsWorker?.dispose();
    _jobsWorker = null;
    if (ft == null) return;
    unawaited(ft.fileModel.close().whenComplete(() => ft.close()));
  }

  void close() {
    _closed = true;
    _idle?.cancel();
    _hide?.cancel();
    _dropConnection();
    status.dispose();
  }
}
