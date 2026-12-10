part of 'group_model.dart';

extension _NativeGroupModel on GroupModel {
  String _prepareNativeGroup() {
    final scope = MdNativeAccountData.scope;
    if (_nativeGroupScope == scope) return scope;
    _nativeGroupScope = scope;
    _nativeGroupPulling = false;
    initialized = false;
    groupLoading.value = false;
    groupLoadError.value = '';
    _statusCode = 200;
    selectedAccessibleItemName.value = '';
    deviceGroups.clear();
    users.clear();
    peers.clear();
    return scope;
  }

  Future<void> _loadNativeGroupCache() async {
    final scope = _prepareNativeGroup();
    final reply = await MdNativeAccountData.request('loadGroupCache', scope);
    if (!MdNativeAccountData.isCurrent(scope) ||
        _nativeGroupPulling ||
        initialized)
      return;
    final cache = reply['value'];
    if (cache is! Map) return;
    _applyNativeGroup(cache, cached: true);
  }

  Future<void> _pullNativeGroup(bool force, bool quiet) async {
    final scope = _prepareNativeGroup();
    bool active() =>
        _nativeGroupScope == scope && MdNativeAccountData.isCurrent(scope);
    if (scope.isEmpty || _nativeGroupPulling || (!force && initialized)) return;
    _nativeGroupPulling = true;
    if (!quiet) {
      groupLoading.value = true;
      groupLoadError.value = '';
    }
    try {
      final reply = await MdNativeAccountData.request('groupDirectory', scope, {
        'previous_status': _statusCode,
      });
      if (!active()) return;
      final data = reply['value'];
      if (data is Map && data['status'] is int) _statusCode = data['status'];
      final error = data is Map ? data['error'] : 'Failed to connect';
      if (error is String) {
        groupLoadError.value =
            '${translate('pull_group_failed_tip')}: ${translate(error)}';
      } else if (data is Map) {
        _applyNativeGroup(data);
      }
      _tryHandlePullError();
    } catch (_) {
      if (active()) groupLoadError.value = translate('pull_group_failed_tip');
    } finally {
      if (_nativeGroupScope == scope) {
        _nativeGroupPulling = false;
        groupLoading.value = false;
        if (active()) {
          initialized = true;
          platformFFI.tryHandle({'name': LoadEvent.group});
          _saveCache();
        }
      }
    }
  }

  void _applyNativeGroup(Map data, {bool cached = false}) {
    final online = {for (final p in peers.where((p) => p.online)) p.id};
    final nextGroups = (data['device_groups'] as List)
        .map((g) => DeviceGroupPayload.fromJson(g))
        .toList();
    final nextUsers = (data['users'] as List)
        .map((u) => UserPayload.fromJson(u))
        .toList();
    final nextPeers = (data['peers'] as List)
        .map((p) => Peer.fromJson(p)..online = online.contains(p['id']))
        .toList();
    deviceGroups.value = nextGroups;
    users.value = nextUsers;
    peers.value = nextPeers;
    if (!cached) {
      final selection = selectedAccessibleItemName.value;
      if (!users.any((u) => u.name == selection) &&
          !deviceGroups.any((g) => g.name == selection)) {
        selectedAccessibleItemName.value = '';
      }
      groupLoadError.value = '';
    }
    _callbackPeerUpdate();
  }
}
