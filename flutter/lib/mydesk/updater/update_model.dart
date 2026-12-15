import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

enum MdUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  ready,
  installing,
  failed,
}

class MdUpdateModel extends ChangeNotifier {
  MdUpdateModel._();

  static final MdUpdateModel instance = MdUpdateModel._();

  MdUpdatePhase _phase = MdUpdatePhase.idle;
  String _currentVersion = '';
  String? _latestVersion;
  String? _notes;
  DateTime? _publishedAt;
  String? _error;
  int? _downloadedBytes;
  int? _totalBytes;
  String? _downloadedPath;
  bool _canInstallInPlace = false;
  bool _hasActiveSessions = false;
  int _downloadRequest = 0;
  bool _readingProgress = false;
  bool _readingSessions = false;
  Timer? _autoCheck;
  Timer? _sessionPoll;

  MdUpdatePhase get phase => _phase;
  String get currentVersion => _currentVersion;
  String? get latestVersion => _latestVersion;
  String? get notes => _notes;
  DateTime? get publishedAt => _publishedAt;
  int? get downloadedBytes => _downloadedBytes;
  int? get totalBytes => _totalBytes;
  String? get error => _error;
  bool get canInstallInPlace => _canInstallInPlace;
  bool get hasActiveSessions => _hasActiveSessions;

  /// Local verified installer for manual installation.
  String? get downloadedPath => _downloadedPath;

  double? get progress {
    final total = _totalBytes;
    final downloaded = _downloadedBytes;
    if (_phase != MdUpdatePhase.downloading ||
        total == null ||
        total == 0 ||
        downloaded == null) {
      return null;
    }
    return (downloaded / total).clamp(0.0, 1.0).toDouble();
  }

  bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.linux);

  bool get _busy =>
      _phase == MdUpdatePhase.checking ||
      _phase == MdUpdatePhase.downloading ||
      _phase == MdUpdatePhase.installing;

  Future<Map<String, dynamic>> _request(String action) async {
    final result =
        jsonDecode(await bind.mainGetCommon(key: 'cc-update:$action'))
            as Map<String, dynamic>;
    if (result['failed'] == true) throw StateError(action);
    return result;
  }

  void _show(MdUpdatePhase phase, [String? error]) {
    _phase = phase;
    _error = error;
    notifyListeners();
  }

  Future<void> check({bool silent = false}) async {
    if (!_supported || _busy) return;
    final previous = _phase;
    _show(MdUpdatePhase.checking);
    try {
      _currentVersion = await bind.mainGetVersion();
      final result = await _request('check');
      _latestVersion = result['version'] as String?;
      _notes = result['notes'] as String?;
      _publishedAt = DateTime.tryParse(result['publishedAt'] as String? ?? '');
      _totalBytes = result['total'] as int?;
      _downloadedPath = result['path'] as String?;
      _downloadedBytes = _downloadedPath == null ? null : _totalBytes;
      _canInstallInPlace = result['canInstall'] == true;
      if (_downloadedPath != null) {
        _show(MdUpdatePhase.ready);
      } else {
        _sessionPoll?.cancel();
        _sessionPoll = null;
        _hasActiveSessions = false;
        _show(result['newer'] == true
            ? MdUpdatePhase.available
            : MdUpdatePhase.upToDate);
      }
    } catch (_) {
      _show(silent ? previous : MdUpdatePhase.failed,
          silent ? null : '无法检查更新，请稍后重试。');
    }
  }

  Future<void> download() async {
    if (!_supported ||
        (_phase != MdUpdatePhase.available && _phase != MdUpdatePhase.failed) ||
        _latestVersion == null) {
      return;
    }
    if (_totalBytes == null) {
      _show(MdUpdatePhase.failed, '当前平台没有适用的更新安装包。');
      return;
    }
    final request = ++_downloadRequest;
    _downloadedBytes = 0;
    _show(MdUpdatePhase.downloading);
    final timer = Timer.periodic(
        const Duration(milliseconds: 300), (_) => unawaited(_pollProgress()));
    try {
      final result = await _request('download:$request');
      if (result['cancelled'] == true) {
        _downloadedBytes = null;
        _show(MdUpdatePhase.available);
        return;
      }
      _downloadedPath = result['path'] as String;
      _downloadedBytes = _totalBytes;
      await _refreshSessions();
      _show(MdUpdatePhase.ready);
      if (_canInstallInPlace) {
        _sessionPoll ??= Timer.periodic(const Duration(seconds: 3), (_) {
          if (_phase == MdUpdatePhase.ready || _phase == MdUpdatePhase.failed) {
            unawaited(_refreshSessions());
          }
        });
      }
    } catch (_) {
      _show(MdUpdatePhase.failed, '下载失败或安装包校验未通过，请重试。');
    } finally {
      timer.cancel();
    }
  }

  Future<void> _pollProgress() async {
    if (_readingProgress || _phase != MdUpdatePhase.downloading) return;
    _readingProgress = true;
    try {
      final result = await _request('status');
      if (_phase == MdUpdatePhase.downloading) {
        _downloadedBytes = result['downloaded'] as int;
        notifyListeners();
      }
    } catch (_) {
      // The download request reports the final result.
    } finally {
      _readingProgress = false;
    }
  }

  Future<void> _refreshSessions() async {
    if (_readingSessions || !_canInstallInPlace) return;
    _readingSessions = true;
    try {
      final result = await _request('sessions');
      _setActiveSessions(result['active'] != false);
    } catch (_) {
      _setActiveSessions(true);
    } finally {
      _readingSessions = false;
    }
  }

  void _setActiveSessions(bool active) {
    if (_hasActiveSessions == active) return;
    _hasActiveSessions = active;
    notifyListeners();
  }

  /// Pass [confirmActiveSessions] only after the user confirms disconnection.
  Future<void> installAndRestart({bool confirmActiveSessions = false}) async {
    if (!_supported || _busy || _downloadedPath == null) return;
    if (!_canInstallInPlace) {
      _show(MdUpdatePhase.ready, '请手动安装已下载的更新。');
      return;
    }
    _show(MdUpdatePhase.installing);
    try {
      await _refreshSessions();
      if (_hasActiveSessions && !confirmActiveSessions) {
        _show(MdUpdatePhase.ready, '有远程会话正在进行，或无法确认会话状态。');
        return;
      }
      await _request(confirmActiveSessions ? 'install-confirmed' : 'install');
    } catch (_) {
      await _refreshSessions();
      _show(MdUpdatePhase.failed, '无法安装更新，请确认会话状态后重试。');
    }
  }

  void cancelDownload() {
    if (_phase != MdUpdatePhase.downloading) return;
    unawaited(_request('cancel:$_downloadRequest').then<void>((_) {},
        onError: (Object _) {
      // The download request remains responsible for reporting the outcome.
    }));
  }

  void startAutoCheck() {
    if (!_supported || _autoCheck != null) return;
    _autoCheck = Timer.periodic(
        const Duration(hours: 6), (_) => unawaited(_checkAndDownload()));
    unawaited(_checkAndDownload());
  }

  Future<void> _checkAndDownload() async {
    if (_busy) return;
    await check(silent: true);
    if (_phase == MdUpdatePhase.available && _totalBytes != null) {
      await download();
    }
  }

  @override
  void dispose() {
    _autoCheck?.cancel();
    _sessionPoll?.cancel();
    super.dispose();
  }
}
