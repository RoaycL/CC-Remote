part of 'update_model.dart';

class _MdNativeUpdate {
  _MdNativeUpdate(this.model) {
    _poll = Timer.periodic(const Duration(milliseconds: 300), (_) => refresh());
  }

  final MdUpdateModel model;
  late final Timer _poll;
  int _revision = 0;
  int readyRevision = 0;

  static const _readKey = 'md-native-update:';

  static _MdNativeUpdate? start(MdUpdateModel model) {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.macOS &&
            defaultTargetPlatform != TargetPlatform.windows)) {
      return null;
    }
    try {
      return _read('activateV1') == 'Y' ? _MdNativeUpdate(model) : null;
    } catch (_) {
      return null;
    }
  }

  static String _read(String action) =>
      bind.mainGetCommonSync(key: '$_readKey$action');

  String? get aboutVersion {
    final raw = _read('about');
    if (raw.isEmpty) return null;
    final about = jsonDecode(raw) as Map<String, dynamic>;
    return about['version'] as String?;
  }

  bool claimPrompt() => _read('claimPrompt') == 'true';

  void cancel() => _read('cancel');

  Future<void> request(String action) async {
    try {
      await bind.mainGetCommon(key: 'md-native-update-command:$action');
    } finally {
      refresh();
    }
  }

  Future<void> check(bool silent) async {
    await request(silent ? 'checkSilent' : 'check');
    // A visible request may have joined the automatic check.
    while (model.phase == MdUpdatePhase.checking) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      refresh();
    }
  }

  void refresh() {
    final raw = _read('$_revision');
    if (raw.isEmpty) return;
    final state = jsonDecode(raw) as Map<String, dynamic>;
    final release = state['release'] as Map<String, dynamic>;
    _revision = state['revision'] as int;
    readyRevision = state['readyRevision'] as int;
    model
      .._phase = MdUpdatePhase.values.byName(state['phase'] as String)
      .._currentVersion = state['currentVersion'] as String
      .._latestVersion = release['version'] as String?
      .._notes = release['notes'] as String?
      .._publishedAt = DateTime.tryParse(
        release['publishedAt'] as String? ?? '',
      )
      .._releasePageUrl = release['releasePageUrl'] as String?
      .._totalBytes = release['total'] as int?
      .._downloadedBytes = state['downloaded'] as int?
      .._canInstallInPlace = release['canInstall'] == true
      .._silentInstall = release['silent'] == true
      .._hasActiveSessions = state['activeSessions'] == true
      .._failedAction = state['manualDownload'] == true
          ? _FailedAction.install
          : null
      .._error = state['error'] as String?;
    model._nativeChanged();
  }

  void dispose() => _poll.cancel();
}
