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
  String? accountScope,
  List<_MdNativeCorePeer> addressBook,
  List<_MdNativeCorePeer> favorites,
  List<_MdNativeCorePeer> recent,
  List<_MdNativeCorePeer> account,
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
        current.accountScope == next.accountScope &&
        listEquals(current.addressBook, next.addressBook) &&
        listEquals(current.favorites, next.favorites) &&
        listEquals(current.recent, next.recent) &&
        listEquals(current.account, next.account);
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
          if (context.accountScope != null) ...{
            'signedIn': true,
            'addressBook': context.addressBook.map(peer).toList(),
            'account': context.account.map(peer).toList(),
          },
          'favorites': context.favorites.map(peer).toList(),
          'recent': context.recent.map(peer).toList(),
        },
      },
    };
  }

  static _MdNativeDevicesContext? inputs(
      MdLang locale, MdNavState nav, bool open) {
    final devices = MdDevices.instance;
    final scope = devices.nativeSignedInScope;
    if (gFFI.userModel.isLogin && scope == null) return null;
    final selfId = devices.selfId;
    final sessions = MdRemoteSessions.instance;
    final badges = <String, int>{};
    bool isRemotePeer(Peer p) => !isThisDevice(p, selfId: selfId);
    _MdNativeCorePeer peer(Peer p) => (
      id: p.id,
      alias: p.alias,
      hostname: p.hostname,
      platform: p.platform,
      online: scope == null ? mdPeerOnline(p) : p.online,
      badge: badges.putIfAbsent(p.id, () => sessions.countOf(p.id)),
    );
    final deviceId = nav.deviceId;
    return (
      locale: locale,
      selfId: selfId,
      selected: switch (nav.nav) {
        MdNav.allDevices => 'all',
        MdNav.device when deviceId != null => 'device:$deviceId',
        _ => null,
      },
      open: open,
      accountScope: scope,
      addressBook: scope == null
          ? const []
          : devices.nativeAddressBook.map(peer).toList(),
      favorites:
          (scope == null
                  ? devices.favorites.where(isRemotePeer)
                  : devices.favorites)
              .map(peer)
              .toList(),
      recent:
          (scope == null ? devices.recent.where(isRemotePeer) : devices.recent)
              .map(peer)
              .toList(),
      account: scope == null
          ? const []
          : devices.nativeOwnedDevices.map(peer).toList(),
    );
  }
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  bool get _nativePeerPresence =>
      MdHomeShell._nativeCoreOptIn == true && !gFFI.userModel.isLogin;

  _MdNativeDevicesContext? _liveNativeDevices(_MdNativeCoreContext? assist) =>
      assist == null ? null : _MdNativeCoreDevices.inputs(assist.locale, shellNav, _sectionOpen('devices'));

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
