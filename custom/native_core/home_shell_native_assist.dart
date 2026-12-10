class _MdNativeCoreAssistPage {
  static int _lastRevision = 0;
  int _revision = 0;
  Map<String, Object?>? _inputs;
  String? _encoded;

  void clear() {
    _inputs = null;
    _encoded = null;
  }

  void track(Map<String, Object?> inputs) {
    final encoded = jsonEncode(inputs);
    if (_encoded == encoded) return;
    _inputs = inputs;
    _encoded = encoded;
    _revision = ++_lastRevision;
  }

  Map<String, Object?>? get report {
    final inputs = _inputs;
    return inputs == null ? null : {'revision': _revision, 'payload': inputs};
  }

  bool accepts(Object? revision, Map<String, Object?> live) =>
      revision is int && revision == _revision && _encoded == jsonEncode(live);
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  bool get _showsNativeAssistPage =>
      shellNativePage(shellNav) && mdHomePage(shellNav).page == MdNav.assist;

  Map<String, Object?> _nativeAssistPage() {
    final setup = MdSetupState.instance.items();
    (_nativeCoreAssistPage ??= _MdNativeCoreAssistPage())
        .track(mdAssistNativeInputs(setup));
    return mdAssistNative(setupItems: setup);
  }

  bool get _acceptsNativeAssistEvent =>
      mounted &&
      MdHomeShell._nativeCoreOptIn == true &&
      shellOn &&
      _liveNativeCoreContext() != null &&
      _showsNativeAssistPage;

  Future<void> _onNativeAssistPageAction(String? id, Object? value) async {
    final tracker = _nativeCoreAssistPage;
    if (!_acceptsNativeAssistEvent || tracker == null || value is! Map) return;
    final revision = value['revision'];
    final setup = MdSetupState.instance.items();
    if (!tracker.accepts(revision, mdAssistNativeInputs(setup))) return;
    await mdAssistNativeEvent(
      context,
      id,
      value['value'],
      () async =>
          await mdRemoteBlocked() ||
          !_acceptsNativeAssistEvent ||
          !tracker.accepts(
            revision,
            mdAssistNativeInputs(MdSetupState.instance.items()),
          ),
      shellChanged,
      setupItems: setup,
    );
  }
}
