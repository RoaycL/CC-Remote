typedef _MdNativeFavoritePeer = ({
  String id,
  String alias,
  String hostname,
  String platform,
  bool online,
});

typedef _MdNativeFavoritesInputs = ({
  List<_MdNativeFavoritePeer> favorites,
  bool swiftUI,
  bool showPresence,
  Map<String, String> labels,
});

class _MdNativeCoreFavorites {
  static int _lastRevision = 0;
  int _revision = 0;
  _MdNativeFavoritesInputs? _inputs;
  bool _onPage = false;
  String? _openedPeer;

  void trackRoute(MdNavState? route) {
    if (route?.nav == MdNav.favorites) {
      _openedPeer = null;
      return;
    }
    _onPage = false;
    if (_openedPeer == null ||
        route?.nav != MdNav.device ||
        route?.deviceId != _openedPeer) {
      _inputs = null;
      _openedPeer = null;
    }
  }

  bool _matches(_MdNativeFavoritesInputs next) {
    final current = _inputs;
    return current != null &&
        current.swiftUI == next.swiftUI &&
        current.showPresence == next.showPresence &&
        listEquals(current.favorites, next.favorites) &&
        mapEquals(current.labels, next.labels);
  }

  bool accepts(
    Object? revision,
    _MdNativeFavoritesInputs live, {
    required bool onPage,
  }) =>
      revision is int &&
      revision == _revision &&
      (!onPage || _onPage) &&
      _matches(live);

  Map<String, Object> report(_MdNativeFavoritesInputs next) {
    if (!_onPage || !_matches(next)) {
      _inputs = next;
      _revision = ++_lastRevision;
    }
    _onPage = true;
    return {
      'nativeCoreFavorites': {
        'revision': _revision,
        'payload': {
          'favorites': [
            for (final p in next.favorites)
              {
                'id': p.id,
                'alias': p.alias,
                'hostname': p.hostname,
                'platform': p.platform,
                'online': p.online,
              },
          ],
          'swiftUI': next.swiftUI,
          if (!next.showPresence) 'showPresence': false,
          'labels': next.labels,
        },
      },
    };
  }

  Map<String, Object> followReport() => _inputs == null
      ? const {}
      : {
          'nativeCoreFavorites': {'revision': _revision},
        };

  static _MdNativeFavoritesInputs inputs({bool showPresence = true}) => (
    favorites: [
      for (final p in MdDevices.instance.favorites)
        (
          id: p.id,
          alias: p.alias,
          hostname: p.hostname,
          platform: p.platform,
          online: showPresence && mdPeerOnline(p),
        ),
    ],
    swiftUI: MdShell.swiftUIPages,
    showPresence: showPresence,
    labels: {
      'unnamed': tr('远程设备'),
      'add': tr('添加收藏设备'),
      'connect': tr('连接'),
      'rename': tr('修改备注'),
      'remove': tr('取消收藏'),
      'emptyTitle': tr('暂无收藏设备'),
      'emptyHint': tr('点击右上角「添加收藏设备」，把常用设备放在这里'),
      'online': tr('在线'),
      'offline': tr('离线'),
    },
  );
}

extension<T extends StatefulWidget> on MdHomeShell<T> {
  Map<String, Object> _nativeFavoritesReport(MdNav page) {
    if (gFFI.userModel.isLogin) return const {};
    return switch (page) {
      MdNav.favorites =>
        (_nativeCoreFavorites ??= _MdNativeCoreFavorites()).report(
          _MdNativeCoreFavorites.inputs(),
        ),
      MdNav.device => _nativeCoreFavorites?.followReport() ?? const {},
      _ => const {},
    };
  }

  Future<void> _onNativeFavoritesAction(String? id, Object? value) async {
    final tracker = _nativeCoreFavorites;
    if (MdHomeShell._nativeCoreOptIn != true ||
        tracker == null ||
        !shellOn ||
        _liveNativeCoreContext() == null ||
        gFFI.userModel.isLogin ||
        value is! Map) {
      return;
    }
    final nav = shellNav;
    final onPage = nav.nav == MdNav.favorites;
    final target = value['value'];
    final follow = value['follow'] == true;
    final followingOpen =
        id == 'connect' &&
        nav.nav == MdNav.device &&
        target is String &&
        nav.deviceId == target &&
        tracker._openedPeer == target;
    if (!(follow
            ? followingOpen || (isWindows && onPage && id == 'connect')
            : onPage) ||
        !tracker.accepts(
          value['revision'],
          _MdNativeCoreFavorites.inputs(),
          onPage: onPage,
        )) {
      return;
    }
    if (follow) tracker._openedPeer = null;
    await mdFavoritesNativeEvent(context, id, target, (p) {
      tracker._openedPeer = p.id;
      shellGo(MdNavState(MdNav.device, p.id));
    });
  }
}
