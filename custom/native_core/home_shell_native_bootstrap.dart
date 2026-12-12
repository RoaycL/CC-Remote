class MdBootstrapDevices {
  final _sidebar = _MdNativeCoreDevices();
  final _allDevices = _MdNativeCoreAllDevices();
  final _favorites = _MdNativeCoreFavorites();
  final _windowsDeviceMenu = MdWindowsDeviceMenu();
  final _portForward = MdPortForwardHome();
  _MdNativeCoreContext? _assist;
  int _assistRevision = 0;
  bool _devicesOpen = true;
  bool assistOpen = true;
  MdNavState _route = MdNavState(MdNav.assist);
  ({
    MdNavState route,
    String scope,
    String? kind,
    int? deviceRevision,
    int? portForwardRevision,
    bool deviceProjected,
    Set<String> deviceTiles,
  })?
  _rendered;
  ({
    MdNavState route,
    String scope,
    Map<String, Object?> page,
    Map bar,
    List tools,
  })?
  _detail;
  int _detailRevision = 0;

  static bool _sameReport(Object? first, Object? second) {
    if (first is Map && second is Map) {
      return first.length == second.length &&
          first.keys.every(
            (key) =>
                second.containsKey(key) && _sameReport(first[key], second[key]),
          );
    }
    if (first is List && second is List) {
      return first.length == second.length &&
          Iterable<int>.generate(
            first.length,
          ).every((i) => _sameReport(first[i], second[i]));
    }
    return first == second;
  }

  MdNavState get route {
    if (_route.nav == MdNav.portForward && !MdPortForwardHome.available) {
      go(const MdNavState(MdNav.assist));
    }
    final id = _route.deviceId;
    if (id != null && MdDevices.instance.byId(id) == null) {
      go(MdNavState(MdNav.allDevices));
    }
    return _route;
  }

  void go(MdNavState next) {
    if (next.nav != MdNav.portForward) _portForward.leave();
    if (next.nav != MdNav.allDevices) _windowsDeviceMenu.leave();
    _route = next;
    _allDevices.trackRoute(next);
    _favorites.trackRoute(next);
  }

  String get scope => MdNativeAccountData.scope;

  bool get renderedScopeIsCurrent => _rendered?.scope == scope;

  Iterable<String> get portForwardPeers => MdPortForwardHome.peers.keys;

  Future<void> portForwardEvent(
    BuildContext context,
    String id,
    Object? value,
    bool Function() current,
    VoidCallback changed,
    Future<Object?> Function(Map<String, Object?>) command,
  ) async {
    final frame = _rendered;
    if (value is! Map ||
        frame == null ||
        frame.kind != 'portForward' ||
        frame.portForwardRevision != value['revision'] ||
        frame.scope != scope ||
        route.nav != MdNav.portForward ||
        !current()) {
      return;
    }
    await _portForward.event(
      context,
      id,
      value,
      scope: frame.scope,
      current: () =>
          route.nav == MdNav.portForward && frame.scope == scope && current(),
      changed: changed,
      command: command,
    );
  }

  void suspend() {
    _windowsDeviceMenu.leave();
    _portForward.leave();
    _assist = null;
    _sidebar.track(null);
    _allDevices.trackRoute(null);
    _favorites.trackRoute(null);
    _detail = null;
    _rendered = null;
  }

  Map<String, Object?>? detailReport(MdNavState route) {
    final id = route.deviceId;
    final peer = id == null ? null : MdDevices.instance.byId(id);
    if (peer == null) return null;
    return {...mdDeviceNative(peer), if (MdShell.swiftUIPages) 'swiftUI': true};
  }

  void applied(MdNavState route, String scope, Map<String, dynamic> report) {
    final page = report['page'] as Map?;
    final revision = page?['revision'];
    final section = (report['sections'] as List?)?.firstOrNull;
    _rendered = (
      route: route,
      scope: scope,
      kind: page?['kind'] as String?,
      deviceRevision: page?['bootstrapDeviceRevision'] as int?,
      portForwardRevision: revision is int ? revision : null,
      deviceProjected: page?['bootstrapDeviceProjected'] == true,
      deviceTiles: {
        if (section is Map && section['id'] == 'devices')
          for (final row in section['items'] as List) row['id'] as String,
      },
    );
  }

  void report(
    Map<String, dynamic> raw,
    MdNavState route, {
    required bool eligible,
    required bool accountOpen,
    required Map<String, Object?>? detail,
  }) {
    final page = accountOpen ? const MdNavState(MdNav.account) : route;
    raw['bootstrapDevices'] = true;
    raw['portForwardAvailable'] = MdPortForwardHome.available;
    if (page.nav != MdNav.portForward) _portForward.leave();
    if (page.nav != MdNav.device || !eligible) _detail = null;
    _allDevices.trackRoute(eligible ? page : null);
    _favorites.trackRoute(eligible ? page : null);
    final locale = MdI18n.current;
    final assist = eligible
        ? (
            locale: locale,
            selected: switch (page.nav) {
              MdNav.assist => 'assist',
              MdNav.favorites => 'favorites',
              _ => 'other',
            },
            open: assistOpen,
          )
        : null;
    if (assist != _assist) {
      _assist = assist;
      _assistRevision = ++MdHomeShell._lastNativeCoreRevision;
    }
    _sidebar.track(
      eligible ? _MdNativeCoreDevices.inputs(locale, page, _devicesOpen) : null,
    );
    if (assist != null) {
      raw['nativeCore'] = {
        'revision': _assistRevision,
        'locale': locale.name,
        'selected': assist.selected,
        'open': assist.open,
      };
      raw.addAll(_sidebar.report());
    }

    final devices = MdDevices.instance;
    final showPresence = !gFFI.userModel.isLogin;
    final sidebar = showPresence
        ? devices.sidebar.where((p) => !isThisDevice(p))
        : devices.sidebar;
    raw['sections'] = [
      {
        'id': 'devices',
        'title': tr('我的设备'),
        'symbol': 'macbook.and.iphone',
        'fallback': 'desktopcomputer',
        'open': _devicesOpen,
        'items': [
          for (final peer in sidebar.take(MdHomeShell._maxSidebarDevices))
            _sidebarRow(peer, page),
          {
            'id': 'all',
            'kind': 'grid',
            'label': tr('全部设备'),
            'selected': page.nav == MdNav.allDevices,
          },
        ],
      },
      ...raw['sections'] as List,
    ];

    final deviceMenu = _windowsDeviceMenu.report(
      active: eligible && page.nav == MdNav.allDevices,
    );
    if (deviceMenu != null) raw['deviceGridMenu'] = deviceMenu;

    switch (page.nav) {
      case MdNav.allDevices:
        if (MdShell.swiftUIPages || isWindows) {
          raw['deviceGridWakes'] = mdDeviceGridWakes();
          raw['deviceGridLocal'] = mdDeviceGridLocal();
        }
        if (MdShell.swiftUIPages) raw['deviceGridTools'] = mdDeviceGridTools();
        if (eligible && (showPresence || devices.nativeSignedInScope != null)) {
          raw.addAll(_allDevices.report(_MdNativeCoreAllDevices.inputs()));
        }
        raw['page'] = mdAllDevicesNative(
          devices.all,
          showPresence: showPresence,
        );
      case MdNav.favorites:
        if (eligible) {
          raw.addAll(
            _favorites.report(
              _MdNativeCoreFavorites.inputs(showPresence: showPresence),
            ),
          );
        }
        raw['page'] = {
          ...mdFavoritesNative(showPresence: showPresence),
          if (MdShell.swiftUIPages)
            'swiftUI': {'online': tr('在线'), 'offline': tr('离线')},
        };
      case MdNav.portForward:
        raw['page'] = _portForward.report(scope, raw['page'] as Map);
      case MdNav.device:
        final peer = devices.byId(page.deviceId ?? '');
        if (peer == null || detail == null) return;
        if (eligible) {
          raw.addAll(_allDevices.followReport());
          raw.addAll(_favorites.followReport());
        }
        final online = mdPeerOnline(peer);
        final bar = raw['bar'] as Map;
        bar.addAll({
          'title': mdDisplayName(peer),
          'status': online ? 'online' : 'offline',
          'statusText': online ? tr('在线') : tr('离线'),
          'dim': !peer.online,
          'peerMenu': mdNativeMenuNodes(mdPeerMenuItems(peer)),
          'peerMenuTooltip': tr('更多操作'),
        });
        final projected = _sameReport(raw['page'], detail);
        final current = _detail;
        final tools = raw['tools'] as List;
        if (eligible &&
            (current == null ||
                current.route != route ||
                current.scope != scope ||
                !_sameReport(current.page, detail) ||
                !_sameReport(current.bar, bar) ||
                !_sameReport(current.tools, tools))) {
          _detail = (
            route: route,
            scope: scope,
            page: detail,
            bar: Map.of(bar),
            tools: tools,
          );
          _detailRevision = ++_MdNativePresentation._lastRevision;
        }
        if (eligible) {
          final inputs = _MdHomeTopBar.inputs(mdDisplayName(peer), peer);
          if (isMacOS) raw['windowTitle'] = inputs['windowTitle'];
          raw['nativeCoreTopBar'] = {
            'revision': _detailRevision,
            'payload': {
              ...inputs,
              'captions': {'minimize': bar['minimize'], 'close': bar['close']},
              'bootstrapTools': tools,
            },
          };
        }
        raw['page'] = {
          if (projected) ...(raw['page'] as Map) else ...detail,
          if (eligible) 'bootstrapDeviceRevision': _detailRevision,
          if (projected) 'bootstrapDeviceProjected': true,
        };
      default:
        break;
    }
  }

  bool acceptsTopBar(Object? event) {
    final rendered = _rendered;
    final shown = _detail;
    return event is Map &&
        rendered != null &&
        shown != null &&
        route == shown.route &&
        rendered.scope == scope &&
        shown.scope == rendered.scope &&
        event['revision'] == _detailRevision &&
        rendered.deviceRevision == _detailRevision;
  }

  Map<String, Object> _sidebarRow(Peer peer, MdNavState route) {
    final badge = MdRemoteSessions.instance.countOf(peer.id);
    return {
      'id': 'device:${peer.id}',
      'kind': 'device',
      'label': mdDisplayName(peer),
      'online': peer.online,
      'dim': !peer.online,
      'symbol': mdPlatformSymbol(peer),
      'fallback': 'desktopcomputer',
      'selected': route.nav == MdNav.device && route.deviceId == peer.id,
      'badge': badge,
      'badgeTooltip': tr('{0} 个远程连接', [badge]),
    };
  }

  bool sidebarEvent(
    String type,
    String id,
    Object? value, {
    required bool accountOpen,
    required ValueChanged<MdNavState> navigate,
  }) {
    if (type != 'nav' &&
        type != 'homeNav' &&
        type != 'toggle' &&
        type != 'nativeCoreNavigate' &&
        type != 'nativeCoreDevicesNavigate' &&
        type != 'nativeCoreDevicesToggle') {
      return false;
    }
    final rendered = _rendered;
    if (rendered == null || rendered.route != route || rendered.scope != scope) {
      return false;
    }
    final assist = id == 'assist' || id == 'favorites';
    final toggle = type == 'toggle' || type == 'nativeCoreDevicesToggle';
    final page = accountOpen ? const MdNavState(MdNav.account) : route;
    final homeNav = type == 'homeNav';
    final portForward = id == 'portForward';
    if (homeNav &&
        (!MdShell.swiftUIPages ||
            accountOpen ||
            (!assist && id != 'all' && !portForward) ||
            !const {'allDevices', 'assist', 'favorites', 'portForward'}.contains(rendered.kind))) {
      return false;
    }
    if (type == 'nativeCoreNavigate' && (value != _assistRevision || !assist)) {
      return false;
    }
    if (type.startsWith('nativeCoreDevices') &&
        !_sidebar.accepts(
          value,
          _MdNativeCoreDevices.inputs(MdI18n.current, page, _devicesOpen),
          requiresOpen: !toggle,
        )) {
      return false;
    }
    if (toggle) {
      if (id == 'assist') {
        assistOpen = !assistOpen;
      } else if (id == 'devices') {
        _devicesOpen = !_devicesOpen;
      } else {
        return false;
      }
      return true;
    }
    if (portForward) {
      if ((type != 'nav' && !homeNav) ||
          !MdPortForwardHome.available ||
          !const {'allDevices', 'assist', 'favorites', 'portForward'}.contains(rendered.kind)) {
        return false;
      }
    } else if (!homeNav && (assist ? !assistOpen : !_devicesOpen)) {
      return false;
    }
    final next = switch (id) {
      'assist' => MdNavState(MdNav.assist),
      'favorites' => MdNavState(MdNav.favorites),
      'all' => MdNavState(MdNav.allDevices),
      'portForward' => const MdNavState(MdNav.portForward),
      _ when id.startsWith('device:') => MdNavState(
        MdNav.device,
        id.substring(7),
      ),
      _ => null,
    };
    if (next == null) return false;
    if (next.deviceId case final String peer) {
      if (!rendered.deviceTiles.contains(id) ||
          MdDevices.instance.byId(peer) == null) {
        return false;
      }
    }
    navigate(next);
    return true;
  }

  Future<void> pageEvent(
    BuildContext context,
    String type,
    String? id,
    Object? event,
    bool Function() current,
    VoidCallback changed,
    Future<bool> Function(
      Map<String, Object?>,
      Map<String, Object?>, {
      MdNavState? route,
    }) validateDetail,
  ) async {
    final rendered = _rendered;
    final nav = route;
    if (rendered == null || rendered.scope != scope) return;
    if (id == 'reloadLocal' &&
        MdShell.swiftUIPages &&
        (type == 'page' || type == 'nativeCoreAllDevicesFallback')) {
      if (nav.nav == MdNav.allDevices || nav.nav == MdNav.favorites) {
        bind.mainLoadRecentPeers();
        bind.mainLoadFavPeers();
      }
      return;
    }
    final all = type == 'nativeCoreAllDevicesAction';
    final favorite = type == 'nativeCoreFavoritesAction';
    if (all || favorite) {
      if (event is! Map) return;
      final target = event['value'];
      final onPage = nav.nav == (all ? MdNav.allDevices : MdNav.favorites);
      final openedPeer = all ? _allDevices._openedPeer : _favorites._openedPeer;
      final follow = event['follow'] == true && id == 'connect';
      final following =
          follow &&
          target is String &&
          target == openedPeer &&
          nav.nav == MdNav.device &&
          nav.deviceId == target;
      if (!following && !(onPage && rendered.route == nav)) return;
      if (all && event['preferenceReadback'] == true) {
        MdDevicePrefs.instance.reload();
        return;
      }
      if (all) {
        if (!_allDevices.accepts(
          event['revision'],
          _MdNativeCoreAllDevices.inputs(),
          onPage: onPage,
        )) {
          return;
        }
        if (following) _allDevices._openedPeer = null;
        mdAllDevicesNativeEvent(context, id, target, (peer) {
          _allDevices._openedPeer = peer.id;
          go(MdNavState(MdNav.device, peer.id));
          changed();
        });
      } else {
        if (!_favorites.accepts(
          event['revision'],
          _MdNativeCoreFavorites.inputs(showPresence: !gFFI.userModel.isLogin),
          onPage: onPage,
        )) {
          return;
        }
        if (following) _favorites._openedPeer = null;
        await mdFavoritesNativeEvent(context, id, target, (peer) {
          _favorites._openedPeer = peer.id;
          go(MdNavState(MdNav.device, peer.id));
          changed();
        });
      }
      return;
    }
    if (rendered.route != nav || rendered.kind != nav.nav.name) return;
    if (nav.nav == MdNav.allDevices && type == 'windowsDeviceMenu' && id == 'run') {
      await _windowsDeviceMenu.run(
        context,
        event,
        () => current() && route == nav && rendered.scope == scope,
        changed,
      );
      return;
    }
    void open(Peer peer) {
      go(MdNavState(MdNav.device, peer.id));
      changed();
    }

    if (nav.nav == MdNav.allDevices &&
        MdShell.swiftUIPages &&
        type == 'nativeCoreAllDevicesFallback' &&
        (id == 'shareLocalDevice' || id == 'deviceGridTool')) {
      await mdDeviceGridEvent(
        context,
        id,
        event,
        () =>
            current() &&
            route == nav &&
            rendered.scope == scope &&
            _rendered?.scope == rendered.scope &&
            _rendered?.route == nav,
        validateTool: (peerId, tool) async {
          final target = MdNavState(MdNav.device, peerId);
          final detail = detailReport(target);
          return detail != null &&
              await validateDetail(detail, {
                'id': 'moreMenu',
                'value': tool.index,
              }, route: target);
        },
      );
    } else if (nav.nav == MdNav.allDevices &&
        (type == 'nativeCoreAllDevicesFallback' ||
            (isWindows && type == 'page' && id == 'wakeDevice'))) {
      mdAllDevicesNativeEvent(context, id, event, open);
    } else if (nav.nav == MdNav.favorites &&
        type == 'nativeCoreFavoritesFallback') {
      await mdFavoritesNativeEvent(context, id, event, open);
    } else if (nav.nav == MdNav.device &&
        id != null &&
        event is Map &&
        (type == 'bootstrapDevice' ||
            (type == 'nativeCoreTopBarAction' && id == 'peerMenu'))) {
      await _detailAction(
        context,
        nav,
        id,
        event,
        projected: rendered.deviceProjected,
        current: current,
        changed: changed,
        validate: validateDetail,
      );
    }
  }

  Future<void> _detailAction(
    BuildContext context,
    MdNavState nav,
    String id,
    Map event, {
    required bool projected,
    required bool Function() current,
    required VoidCallback changed,
    required Future<bool> Function(
      Map<String, Object?>,
      Map<String, Object?>,
    )
    validate,
  }) async {
    final shown = _detail;
    bool stillCurrent() =>
        shown != null &&
        shown == _detail &&
        context.mounted &&
        current() &&
        nav == route &&
        shown.scope == scope &&
        event['revision'] == _detailRevision &&
        _sameReport(shown.page, detailReport(nav));
    if (shown == null || !stillCurrent()) return;
    final value = event['value'];
    final peer = MdDevices.instance.byId(nav.deviceId ?? '');
    if (peer == null) return;
    if (id == 'peerMenu') {
      final items = mdPeerMenuItems(peer);
      final displayed = shown.bar['peerMenu'];
      if (value is! int ||
          value < 0 ||
          value >= items.length ||
          !items[value].enabled ||
          !_sameReport(displayed, mdNativeMenuNodes(items))) {
        return;
      }
      await mdPeerMenuRun(context, peer, items[value].value, () {
        if (route != nav || shown.scope != scope) return;
        go(MdNavState(MdNav.allDevices));
        changed();
      });
      return;
    }
    if (projected) {
      final accepted = await validate(shown.page, {
        'id': id,
        if (value != null) 'value': value,
      });
      if (!accepted || !stillCurrent()) return;
    }
    await mdDeviceNativeEvent(
      context,
      peer,
      id,
      value,
      () async => await mdRemoteBlocked() || !stillCurrent(),
    );
  }
}
