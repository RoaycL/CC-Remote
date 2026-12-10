class _MdNativePresentation {
  static int _lastRevision = 0;
  int _revision = 0;
  String? _encoded;

  int? get revision => _encoded == null ? null : _revision;

  void clear() => _encoded = null;

  int report(
    Map<String, Object?> report,
    String key,
    Map<String, Object?> inputs, {
    String? instance,
  }) {
    final encoded = jsonEncode([inputs, instance]);
    if (_encoded != encoded) {
      _encoded = encoded;
      _revision = ++_lastRevision;
    }
    report[key] = {'revision': _revision, 'payload': inputs};
    return _revision;
  }

  bool accepts(
    Object? revision,
    Map<String, Object?> inputs, {
    String? instance,
  }) =>
      revision is int &&
      revision == _revision &&
      _encoded == jsonEncode([inputs, instance]);
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  bool get _nativePresentationEligible =>
      MdHomeShell._nativeCoreOptIn == true &&
      MdShell.available == true &&
      !MdShellRouteObserver.instance.blocked;

  void _reportNativeNotice(Map<String, Object?> report) {
    if (!_nativePresentationEligible || !isMacOS) return;
    final model = MdServiceReload.instance;
    final revision = (_nativeCoreNotice ??= _MdNativePresentation()).report(
      report,
      'nativeCoreNotice',
      model.nativeInputs(),
    );
    final notice = report['notice'];
    if (notice is Map<String, Object?>) {
      notice['nativeCoreInputRevision'] = revision;
    }
  }

  void _onNativeNoticeAction(String? id, Object? event) {
    final model = MdServiceReload.instance;
    if (!_nativePresentationEligible ||
        !shellOn ||
        shellFullWindow ||
        event is! Map ||
        _nativeCoreNotice?.accepts(event['revision'], model.nativeInputs()) !=
            true ||
        !model.show ||
        model.busy) {
      return;
    }
    if (id == 'reload') unawaited(model.reload());
    if (id == 'later') model.dismiss();
  }
}
