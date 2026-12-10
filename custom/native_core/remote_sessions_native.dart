  static const _native = 'md-native-remote-sessions';
  String _nativeScope = '';
  bool _listening = false;

  void _watchNative() {
    if (!_listening) {
      _listening = true;
      platformFFI.registerEventHandler('$_native-watch', '$_native-watch',
          (event) async {
        if (_watchers == 0 ||
            event['revision'] != _generation ||
            event['scope'] != MdNativeDeviceServices.scope) {
          return;
        }
        final rows = event['rows'];
        if (rows is! Map<String, dynamic>) return;
        final hadRows = _sessions.isNotEmpty;
        _sessions = {
          for (final entry in rows.entries)
            entry.key: List.unmodifiable(
              (entry.value as List).map(
                (item) => MdRemoteSession.fromJson(item as Map<String, dynamic>),
              ),
            ),
        };
        _nativeScope = event['scope'] as String;
        if (_sessions.isNotEmpty || hadRows) notifyListeners();
      });
    }
    final control = jsonEncode([_generation, _watchers != 0]);
    bind.mainGetCommonSync(key: '$_native-watch:$control');
  }

