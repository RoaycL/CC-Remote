typedef _MdNativeCorePeer = ({
  String id,
  String alias,
  String hostname,
  String platform,
  bool online,
  int badge,
});

typedef _MdNativeDevicesContext = ({
  MdLang locale,
  String selfId,
  String? selected,
  bool open,
  List<_MdNativeCorePeer> favorites,
  List<_MdNativeCorePeer> recent,
});

class _MdNativeCoreDevices {
  static int _lastRevision = 0;
  int _revision = 0;
  _MdNativeDevicesContext? _context;

  bool _matches(_MdNativeDevicesContext? next) {
    final current = _context;
    if (current == null || next == null) return current == next;
    return current.locale == next.locale &&
        current.selfId == next.selfId &&
        current.selected == next.selected &&
        current.open == next.open &&
        listEquals(current.favorites, next.favorites) &&
        listEquals(current.recent, next.recent);
  }

  void track(_MdNativeDevicesContext? next) {
    if (_matches(next)) return;
    _context = next;
    _revision = ++_lastRevision;
  }

  bool accepts(
    Object? revision,
    _MdNativeDevicesContext? live, {
    required bool requiresOpen,
  }) =>
      revision is int &&
      revision == _revision &&
      live != null &&
      (!requiresOpen || live.open) &&
      _matches(live);

  Map<String, Object> report() {
    final context = _context;
    if (context == null) return const {};
    Map<String, Object> peer(_MdNativeCorePeer p) => {
      'id': p.id,
      'alias': p.alias,
      'hostname': p.hostname,
      'platform': p.platform,
      'online': p.online,
      'badge': p.badge,
    };
    return {
      'nativeCoreDevices': {
        'revision': _revision,
        'payload': {
          'locale': context.locale.name,
          'selfId': context.selfId,
          'selected': context.selected,
          'open': context.open,
          'favorites': context.favorites.map(peer).toList(),
          'recent': context.recent.map(peer).toList(),
        },
      },
    };
  }
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  bool get _nativePeerPresence =>
      MdHomeShell._nativeCoreOptIn == true && !gFFI.userModel.isLogin;

  _MdNativeDevicesContext? _liveNativeDevices(_MdNativeCoreContext? assist) {
    if (assist == null || gFFI.userModel.isLogin) return null;
    final devices = MdDevices.instance;
    final selfId = devices.selfId;
    final sessions = MdRemoteSessions.instance;
    final badges = <String, int>{};
    bool isRemotePeer(Peer p) => !isThisDevice(p, selfId: selfId);
    _MdNativeCorePeer peer(Peer p) => (
      id: p.id,
      alias: p.alias,
      hostname: p.hostname,
      platform: p.platform,
      online: mdPeerOnline(p),
      badge: badges.putIfAbsent(p.id, () => sessions.countOf(p.id)),
    );
    final nav = shellNav;
    final deviceId = nav.deviceId;
    return (
      locale: assist.locale,
      selfId: selfId,
      selected: switch (nav.nav) {
        MdNav.allDevices => 'all',
        MdNav.device when deviceId != null => 'device:$deviceId',
        _ => null,
      },
      open: _open['devices']!,
      favorites: devices.favorites.where(isRemotePeer).map(peer).toList(),
      recent: devices.recent.where(isRemotePeer).map(peer).toList(),
    );
  }

  bool _acceptNativeCoreDevicesEvent(
    Object? revision, {
    required bool requiresOpen,
  }) {
    return MdHomeShell._nativeCoreOptIn == true &&
        shellOn &&
        _nativeCoreDevices.accepts(
          revision,
          _liveNativeDevices(_liveNativeCoreContext()),
          requiresOpen: requiresOpen,
        );
  }
}
