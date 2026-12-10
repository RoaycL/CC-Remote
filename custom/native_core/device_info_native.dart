  Future<void> _syncNative(String selfId, bool force) async {
    final scope = MdNativeDeviceServices.scope;
    if (_scope != scope) _reset(scope);
    if (scope.isEmpty || _busy) return;
    _busy = true;
    try {
      final value = await MdNativeDeviceServices.request(
        'md-native-device-metadata',
        scope,
        {'op': 'syncInfo', 'id': selfId, 'force': force},
      );
      if (value is! Map ||
          scope != _scope ||
          scope != MdNativeDeviceServices.scope) {
        return;
      }
      final next = {
        for (final entry in value.entries)
          entry.key as String: Map<String, String>.from(entry.value as Map),
      };
      if (!mapEquals(next.map((k, v) => MapEntry(k, v.toString())),
          _devices.map((k, v) => MapEntry(k, v.toString())))) {
        _devices = next;
        notifyListeners();
      }
    } finally {
      _busy = false;
    }
  }

