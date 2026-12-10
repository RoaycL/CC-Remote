part of 'ab_model.dart';

extension _NativeAbModel on AbModel {
  String _prepareNativeAb() {
    final scope = MdNativeAccountData.scope;
    if (_nativeAbScope == scope) return scope;
    _nativeAbScope = scope;
    addressbooks.clear();
    _currentName.value = '';
    _listPullError.value = '';
    _maxPeerOneAb = 0;
    _personalAbGuid = null;
    _pulling = false;
    _pulledOnce = false;
    listInitialized = false;
    legacyMode.value = false;
    _syncAllFromRecent = true;
    return scope;
  }

  Future<void> _loadNativeAbCache() async {
    final scope = _prepareNativeAb();
    final reply = await MdNativeAccountData.request('loadAbCache', scope);
    if (!MdNativeAccountData.isCurrent(scope) ||
        currentAbLoading.value ||
        _pulling ||
        listInitialized)
      return;
    final entries = reply['value'];
    if (entries is! List) return;
    _deserializeCache({'ab_entries': entries}, resetModel: false);
    for (final book in addressbooks.values) {
      book._nativeScope = scope;
    }
    legacyMode.value = addressbooks.containsKey(_legacyAddressBookName);
    trySetCurrentToLast();
  }

  Future<void> _pullNativeAb({
    required ForcePullAb? force,
    required bool quiet,
  }) async {
    final scope = _prepareNativeAb();
    bool currentScope() =>
        _nativeAbScope == scope && MdNativeAccountData.isCurrent(scope);
    if (scope.isEmpty || _pulling || (force == null && _pulledOnce)) return;
    _pulling = true;
    if (!quiet) clearPullErrors();
    try {
      if (!listInitialized || force == ForcePullAb.listAndCurrent) {
        final reply = await MdNativeAccountData.request('abCatalog', scope, {
          'settings': _maxPeerOneAb == 0,
        });
        if (!currentScope()) return;
        final data = reply['value'];
        if (data is! Map<String, dynamic>) {
          _setListPullError('Failed to connect', quiet: quiet);
          return;
        }
        final error = data['error'];
        if (error is String) _setListPullError(error, quiet: quiet);
        if (data['legacy'] == true) {
          legacyMode.value = true;
          _personalAbGuid = null;
          addressbooks.removeWhere((name, _) => name != _legacyAddressBookName);
          addressbooks
                  .putIfAbsent(_legacyAddressBookName, LegacyAb.new)
                  ._nativeScope =
              scope;
        } else if (data['guid'] is String) {
          legacyMode.value = false;
          final guid = _personalAbGuid = data['guid'] as String;
          final limit = data['limit'];
          if (limit is int) _maxPeerOneAb = limit;
          final profiles = {
            _personalAddressBookName: AbProfile(
              guid,
              _personalAddressBookName,
              gFFI.userModel.userName.value,
              null,
              ShareRule.read.value,
              null,
            ),
          };
          for (final row in data['profiles'] as List) {
            final profile = AbProfile.fromJson(row);
            profiles[profile.name] = profile;
          }
          addressbooks.removeWhere((name, _) => !profiles.containsKey(name));
          for (final profile in profiles.values) {
            final book = addressbooks[profile.name];
            if (book is Ab && book.profile.guid == profile.guid) {
              book.setSharedProfile(profile);
              book._nativeScope = scope;
            } else {
              addressbooks[profile.name] = Ab(profile, profile.guid == guid)
                .._nativeScope = scope;
            }
          }
        } else {
          return;
        }
        if (!listInitialized) {
          listInitialized = true;
          trySetCurrentToLast();
        }
        if (!addressbooks.containsKey(_currentName.value)) {
          _currentName.value = legacyMode.value
              ? _legacyAddressBookName
              : _personalAddressBookName;
          _syncAllFromRecent = true;
        }
        await current.pullAb(quiet: quiet);
        if (!currentScope()) return;
        if (!current.isPersonal()) {
          final personal = addressbooks[_personalAddressBookName];
          if (personal != null && !personal.initialized) {
            await personal.pullAb(quiet: quiet);
          }
        }
      } else if (!current.initialized || force == ForcePullAb.current) {
        await current.pullAb(quiet: quiet);
      }
      if (!currentScope()) return;
      _callbackPeerUpdate();
      if (listInitialized && current.initialized) _saveCache();
    } catch (_) {
      if (currentScope())
        _setListPullError('Invalid server response', quiet: quiet);
    } finally {
      if (_nativeAbScope == scope) {
        _pulling = false;
        if (currentScope()) {
          _pulledOnce = true;
          _refreshTab();
        }
      }
    }
  }
}

extension _NativeAbBook on BaseAb {
  bool get _nativeBookCurrent =>
      MdNativeAccountData.isCurrent(_nativeScope) &&
      gFFI.abModel.addressbooks.values.any((book) => identical(book, this));

  Future<T> _withNativeBookWork<T>(Future<T> Function() work, T stale) {
    final next = (_nativeWork ?? Future<void>.value()).then<T>((_) async {
      if (!_nativeBookCurrent) return stale;
      return work();
    });
    _nativeWork = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<Map<String, dynamic>?> _nativeBookRead(
    String op,
    bool quiet, {
    String? guid,
  }) async {
    if (!_nativeBookCurrent) return null;
    final reply = await MdNativeAccountData.request(op, _nativeScope, {
      if (guid != null) 'guid': guid,
      'reset_on_unauthorized': !quiet || pullError.isNotEmpty,
    });
    if (!_nativeBookCurrent) return null;
    final data = reply['value'];
    final error = data is Map ? data['error'] : 'Failed to connect';
    if (!quiet && error is String) {
      pullError.value =
          '${translate('pull_ab_failed_tip')}: ${translate(error)}';
    }
    return data is Map<String, dynamic> ? data : null;
  }
}

extension _NativeLegacyAb on LegacyAb {
  Future<bool> _pullNativeLegacyAb(bool quiet) => _withNativeBookWork(() async {
    final data = await _nativeBookRead('legacyAb', quiet);
    return data != null && _nativeBookCurrent && _applyLegacyRead(data);
  }, false);

  bool _applyLegacyRead(Map<String, dynamic> data) {
    if (data['clear'] == true) {
      tags.clear();
      tagColors.clear();
      peers.clear();
    }
    final limit = data['limit'];
    if (limit is int) licensedDevices = limit;
    final book = data['book'];
    if (book != null) _deserialize(book);
    return data['initialized'] == true;
  }
}

extension _NativeSharedAb on Ab {
  Future<bool> _pullNativeBook(bool quiet) => _withNativeBookWork(() async {
    final guid = profile.guid;
    final data = await _nativeBookRead('abBook', quiet, guid: guid);
    if (data == null || !_nativeBookCurrent || guid != profile.guid)
      return false;
    _applyBookRead(data);
    return data['error'] == null;
  }, false);

  void _applyBookRead(
    Map<String, dynamic> data, {
    bool preserveOnline = false,
  }) {
    final pulledPeers = (data['peers'] as List)
        .map((p) => Peer.fromJson(p))
        .toList();
    if (preserveOnline) {
      final online = {for (final peer in peers.where((p) => p.online)) peer.id};
      for (final peer in pulledPeers) {
        peer.online = online.contains(peer.id);
      }
    }
    final pulledTags = (data['tags'] as List)
        .map((t) => AbTag.fromJson(t))
        .toList();
    peers.value = pulledPeers;
    tags.value = pulledTags.map((tag) => tag.name).toList();
    tagColors.value = {for (final tag in pulledTags) tag.name: tag.color};
  }
}
