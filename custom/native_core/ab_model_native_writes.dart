part of 'ab_model.dart';

const _nativeAbWriteFailed = 'Failed to update address book';

extension _NativeLegacyAbWrite on LegacyAb {
  Future<T> _editNativeLegacy<T>(Future<T> Function(LegacyAb) edit, T stale) =>
      _withNativeBookWork(() async {
        final draft = LegacyAb()
          .._nativeDraftOf = this
          ..licensedDevices = licensedDevices;
        draft.peers.assignAll(peers.map(Peer.copy));
        draft.tags.assignAll(tags);
        draft.tagColors.assignAll(tagColors);
        return edit(draft);
      }, stale);

  Future<bool> _deleteNativeLegacyTag(String tag) => _editNativeLegacy((draft) async {
    final result = await draft.deleteTag(tag);
    if (_nativeBookCurrent && !tags.contains(tag)) selectedTags.remove(tag);
    return result;
  }, false);

  Future<bool> _pushNativeLegacy(bool toastIfFail, bool toastIfSucc) async {
    final live = _nativeDraftOf;
    if (live == null || !live._nativeBookCurrent) return false;
    live.pushError.value = '';
    final reply = await MdNativeAccountData.request(
      'writeAb',
      live._nativeScope,
      {
        'action': 'legacy',
        'bodies': [_serialize()],
      },
    );
    if (!live._nativeBookCurrent) return false;
    final data = reply['value'];
    final readback = data is Map ? data['readback'] : null;
    if (readback is Map<String, dynamic>) {
      live.initialized = live._applyLegacyRead(readback);
      gFFI.abModel._callbackPeerUpdate();
    }
    final error = data is Map ? data['error'] : _nativeAbWriteFailed;
    if (error is String) {
      live.pushError.value =
          '${translate('push_ab_failed_tip')}: ${translate(error)}';
      if (toastIfFail) {
        mdBotToast(contentColor: Colors.red, text: live.pushError.value);
      }
      return false;
    }
    mdAccountEventsBump('ab');
    if (toastIfSucc) showToast(translate('Successful'));
    return true;
  }
}

extension _NativeSharedAbWrite on Ab {
  Future<String?> _editNativeShared(
    String action,
    List<Object> Function() build, {
    bool bump = true,
  }) => _withNativeBookWork(() async {
    if (!canWrite()) return translate('No permission');
    final bodies = build();
    if (bodies.isEmpty) return null;
    final guid = profile.guid;
    final reply = await MdNativeAccountData.request('writeAb', _nativeScope, {
      'guid': guid,
      'action': action,
      'bodies': bodies,
    });
    if (!_nativeBookCurrent || guid != profile.guid)
      return _nativeAbWriteFailed;
    final data = reply['value'];
    final readback = data is Map ? data['readback'] : null;
    if (readback is Map<String, dynamic>) {
      _applyBookRead(readback, preserveOnline: action == 'syncPeers');
      initialized = true;
      gFFI.abModel._callbackPeerUpdate();
    }
    if (bump &&
        data is Map &&
        data.containsKey('readback') &&
        _nativeBookCurrent) {
      mdAccountEventsBump('ab');
    }
    return data is Map ? data['error'] as String? : _nativeAbWriteFailed;
  }, _nativeAbWriteFailed);

  Future<bool> _nativeSharedResult(
    String action,
    List<Object> Function() build, {
    bool toast = true,
    bool bump = true,
  }) async {
    final error = await _editNativeShared(action, build, bump: bump);
    if (error == null) return true;
    if (toast && _nativeBookCurrent) {
      mdBotToast(contentColor: Colors.red, text: error);
    }
    return false;
  }

  Future<String?> _addNativeSharedPeers(List<Map<String, dynamic>> ps) async {
    var full = false;
    final error = await _editNativeShared('addPeer', () {
      final bodies = <Object>[];
      for (final peer in ps) {
        if (peers.any((p) => p.id == peer['id'])) continue;
        if (isFull()) {
          full = true;
          break;
        }
        bodies.add(peer);
      }
      return bodies;
    });
    return error ?? (full ? translate('exceed_max_devices') : null);
  }

  Future<void> _syncNativeShared(List<Peer> recents) async {
    var saveCache = false;
    await _nativeSharedResult(
      'syncPeers',
      () {
        final bodies = <Object>[];
        for (final p in peers) {
          final r = recents.firstWhereOrNull((peer) => peer.id == p.id);
          if (r == null) continue;
          final body = <String, String>{
            if (p.sameServer != true &&
                r.username.isNotEmpty &&
                p.username != r.username)
              'username': r.username,
            if (p.sameServer != true &&
                r.hostname.isNotEmpty &&
                p.hostname != r.hostname)
              'hostname': r.hostname,
            if (p.sameServer != true &&
                r.platform.isNotEmpty &&
                p.platform != r.platform)
              'platform': r.platform,
            if (personal && r.hash.isNotEmpty && p.hash != r.hash)
              'hash': r.hash,
          };
          if (body.isEmpty) continue;
          saveCache |= body.containsKey('hash');
          bodies.add({'id': p.id, ...body});
        }
        return bodies;
      },
      toast: false,
      bump: false,
    );
    if (saveCache && _nativeBookCurrent) gFFI.abModel._saveCache();
  }
}
