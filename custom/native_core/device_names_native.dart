  String _nativeScope = '';

  Future<bool> _requestNative({String? id, String? name}) {
    final session = _session;
    final scope = MdNativeDeviceServices.scope;
    if (_nativeScope != scope || _cacheSession != session) {
      resetAccount();
      _nativeScope = scope;
      _cacheSession = session;
    }
    if (session == null || scope.isEmpty) return Future.value(false);
    final generation = _generation;
    bool current() => generation == _generation &&
        session == _session &&
        scope == MdNativeDeviceServices.scope;
    final result = _pending.then((_) async {
      if (!current()) return false;
      final value = await MdNativeDeviceServices.request(
        'md-native-device-metadata',
        scope,
        id == null
            ? {'op': 'pullNames'}
            : {'op': 'pushName', 'id': id, 'name': name},
      );
      if (value is! Map<String, dynamic> || !current()) return false;
      if (value.values.any((name) => name is! String)) return false;
      final names = Map<String, String>.from(value);
      final changed = !_loaded || !mapEquals(_names, names);
      _loaded = true;
      _names = names;
      if (id != null || changed) notifyListeners();
      return true;
    });
    _pending = result.then<void>((_) {});
    return result;
  }

