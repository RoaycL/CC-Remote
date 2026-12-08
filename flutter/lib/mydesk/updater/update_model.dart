import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import '../i18n/i18n.dart';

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

enum _FailedAction { check, download, install }

class MdUpdateModel extends ChangeNotifier {
  MdUpdateModel._(this._getVersion, this._send);

  @visibleForTesting
  MdUpdateModel.test(this._getVersion, this._send);

  final Future<String> Function() _getVersion;
  final Future<String> Function(String action) _send;

  static final MdUpdateModel instance = MdUpdateModel._(
    () => bind.mainGetVersion(),
    (action) => bind.mainGetCommon(key: 'cc-update:$action'),
  );

  MdUpdatePhase _phase = MdUpdatePhase.idle;
  String _currentVersion = '';
  String? _latestVersion;
  String? _notes;
  String? _releasePageUrl;
  _FailedAction? _failedAction;
  Future<bool>? _checkInFlight;
  Future<void>? _downloadInFlight;
  Future<bool>? _cancelInFlight;
  bool _silentCheck = false;
  DateTime? _publishedAt;
  String? _error;
  int? _downloadedBytes;
  int? _totalBytes;
  String? _downloadedPath;
  bool _canInstallInPlace = false;
  bool _silentInstall = false;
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
  bool get silentInstall => _silentInstall;
  bool get manualOnly => _latestVersion != null && !_canInstallInPlace;
  String? get releasePageUrl => _releasePageUrl;

  /// Installing failed even with the administrator prompt: the last resort is
  /// downloading the installer by hand.
  bool get offerManualDownload =>
      _phase == MdUpdatePhase.failed && _failedAction == _FailedAction.install;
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
    final result = jsonDecode(await _send(action)) as Map<String, dynamic>;
    if (result['failed'] == true) throw StateError(action);
    return result;
  }

  void _show(MdUpdatePhase phase, [String? error]) {
    _phase = phase;
    _error = error;
    notifyListeners();
  }

  Future<void> check({bool silent = false}) => _joinCheck(silent);

  Future<bool> _joinCheck(bool silent) {
    final pending = _checkInFlight;
    if (pending != null) {
      if (!silent) _silentCheck = false;
      return pending;
    }
    if (!_supported || _busy) return Future.value(false);
    _silentCheck = silent;
    final completer = Completer<bool>();
    _checkInFlight = completer.future;
    completer.complete(_check().whenComplete(() => _checkInFlight = null));
    return completer.future;
  }

  Future<bool> _check() async {
    final previous = _phase;
    final previousError = _error;
    _show(MdUpdatePhase.checking);
    try {
      _currentVersion = await _getVersion();
      final result = await _request('check');
      final newer = result['newer'] == true;
      _latestVersion = newer ? result['version'] as String? : null;
      _releasePageUrl = newer ? result['releasePageUrl'] as String? : null;
      _notes = result['notes'] as String?;
      _publishedAt = DateTime.tryParse(result['publishedAt'] as String? ?? '');
      _totalBytes = result['total'] as int?;
      _canInstallInPlace = result['canInstall'] == true;
      _silentInstall = result['silent'] == true;
      _downloadedPath = _canInstallInPlace ? result['path'] as String? : null;
      _downloadedBytes = _downloadedPath == null ? null : _totalBytes;
      _failedAction = null;
      if (_downloadedPath != null) {
        await _showReady();
      } else {
        _sessionPoll?.cancel();
        _sessionPoll = null;
        _hasActiveSessions = false;
        _show(newer ? MdUpdatePhase.available : MdUpdatePhase.upToDate);
      }
      return true;
    } catch (_) {
      if (_silentCheck) {
        _show(previous, previousError);
      } else {
        _failedAction = _FailedAction.check;
        _show(MdUpdatePhase.failed, tr('无法检查更新，请稍后重试。'));
      }
      return false;
    }
  }

  Future<void> retry() {
    switch (_failedAction) {
      case _FailedAction.check:
        return check();
      case _FailedAction.install:
        return installAndRestart();
      case _FailedAction.download:
        return download();
      case null:
        return Future.value();
    }
  }

  Future<void> download() {
    final pending = _downloadInFlight;
    if (pending != null) return pending;
    if (_phase == MdUpdatePhase.failed &&
        _failedAction != _FailedAction.download) {
      return retry();
    }
    if (!_supported ||
        (_phase != MdUpdatePhase.available && _phase != MdUpdatePhase.failed) ||
        _latestVersion == null ||
        !_canInstallInPlace) {
      return Future.value();
    }
    final completer = Completer<void>();
    _downloadInFlight = completer.future;
    completer.complete(
      _download().whenComplete(() => _downloadInFlight = null),
    );
    return completer.future;
  }

  Future<void> _download() async {
    final request = ++_downloadRequest;
    _downloadedBytes = 0;
    _show(MdUpdatePhase.downloading);
    final timer = Timer.periodic(
      const Duration(milliseconds: 300),
      (_) => unawaited(_pollProgress()),
    );
    try {
      final result = await _request('download:$request');
      await _refreshSessions();
      final cancel = _cancelInFlight;
      final cancelled = cancel != null && await cancel;
      if (result['cancelled'] == true || cancelled) {
        _downloadedBytes = null;
        _failedAction = null;
        _show(MdUpdatePhase.available);
        return;
      }
      _downloadedPath = result['path'] as String;
      _downloadedBytes = _totalBytes;
      _failedAction = null;
      _showReadyWithSessionPolling();
    } catch (_) {
      if (await _cancelInFlight == true) {
        _downloadedBytes = null;
        _failedAction = null;
        _show(MdUpdatePhase.available);
      } else {
        _failedAction = _FailedAction.download;
        _show(MdUpdatePhase.failed, tr('下载失败或安装包校验未通过，请重试。'));
      }
    } finally {
      _cancelInFlight = null;
      timer.cancel();
    }
  }

  Future<void> _showReady() async {
    await _refreshSessions();
    _showReadyWithSessionPolling();
  }

  void _showReadyWithSessionPolling() {
    _sessionPoll ??= Timer.periodic(const Duration(seconds: 3), (_) {
      if (_phase == MdUpdatePhase.ready || _phase == MdUpdatePhase.failed) {
        unawaited(_refreshSessions());
      }
    });
    _show(MdUpdatePhase.ready);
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
      _show(MdUpdatePhase.ready, tr('请手动安装已下载的更新。'));
      return;
    }
    _show(MdUpdatePhase.installing);
    try {
      await _refreshSessions();
      if (_hasActiveSessions && !confirmActiveSessions) {
        _show(MdUpdatePhase.ready, tr('有远程会话正在进行，或无法确认会话状态。'));
        return;
      }
      final result = await _request(
        confirmActiveSessions ? 'install-confirmed' : 'install',
      );
      if (result['missing'] == true) {
        _downloadedPath = null;
        _downloadedBytes = null;
        _failedAction = _FailedAction.download;
        _show(MdUpdatePhase.failed, tr('安装包已丢失或校验未通过，请重新下载。'));
      } else {
        _failedAction = null;
      }
    } catch (_) {
      await _refreshSessions();
      _failedAction = _FailedAction.install;
      _show(MdUpdatePhase.failed, tr('无法安装更新，请确认会话状态后重试。'));
    }
  }

  void cancelDownload() {
    if (_phase != MdUpdatePhase.downloading) return;
    _cancelInFlight ??= _request(
      'cancel:$_downloadRequest',
    ).then((_) => true, onError: (Object _) => false);
  }

  void startAutoCheck() {
    if (!_supported || _autoCheck != null) return;
    _autoCheck = Timer.periodic(
      const Duration(hours: 6),
      (_) => unawaited(_checkAndDownload()),
    );
    unawaited(_checkAndDownload());
  }

  Future<void> _checkAndDownload() async {
    if (_busy) return;
    if (await _joinCheck(true) &&
        _phase == MdUpdatePhase.available &&
        _canInstallInPlace &&
        _totalBytes != null) {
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
