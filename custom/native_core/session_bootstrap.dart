part of 'main.dart';

_MdSessionBootstrap? _mdSessionBootstrap;

bool get mdSessionBootstrapOwnsDispatcher => _mdSessionBootstrap != null;

bool mdSessionBootstrapHandleUrl(String url) {
  final bootstrap = _mdSessionBootstrap;
  if (bootstrap == null || !isAppUriLink(url)) return false;
  bootstrap.handleLink(url, showUnmatched: true);
  return true;
}

class _MdSessionBootstrap with WindowListener {
  static const _startupTimeout = Duration(seconds: 5);
  static bool _guardIncomingLock = false;

  static VoidCallback? get legacyLaunchFailure =>
      (isMacOS || isWindows) &&
          bind.mainGetLocalOption(key: 'md-native-core') == 'Y'
      ? () => unawaited(windowOnTop(null))
      : null;

  static Widget desktopHome(ValueListenable<bool>? recovery) {
    if (recovery != null) {
      return ValueListenableBuilder<bool>(
        valueListenable: recovery,
        builder: (_, recovered, __) =>
            recovered ? desktopHome(null) : const SizedBox.expand(),
      );
    }
    if (!_guardIncomingLock) return const DesktopTabPage();
    return ListenableBuilder(
      listenable: MdAppLock.instance,
      builder: (_, __) => MdAppLock.instance.locked
          ? const MdLockView()
          : const DesktopTabPage(),
    );
  }

  Future<void>? _legacy;
  Route<void>? _flutterHomeRoute;
  final _recovery = ValueNotifier(false);
  final _windowReady = Completer<void>();
  final _routes = MdShellRouteObserver.instance;
  final _lock = MdAppLock.instance;
  final _lockCover = MdLockNative.instance;
  final _incoming = MdIncomingState.instance;
  final _notice = MdServiceReload.instance;
  final _settings = MdSettings.instance;
  final _setup = MdSetupState.instance;
  final _devices = MdBootstrapDevices();
  late final Future<void> _cachesReady = _loadMainCaches().catchError((Object _) {
    debugPrint('Main window could not load its caches');
    unawaited(_recover());
  });
  Timer? _assistPoll;
  bool _polling = false;
  bool? _serviceStopped;
  bool _dirty = false;
  bool _rendering = false;
  String? _assistInputs;
  int _assistRevision = 0;
  bool _renderedLock = false;
  int _incomingRevision = 0;
  ({int revision, String inputs})? _renderedIncoming;
  List<dynamic> _renderedTools = const [];
  String? _profileOwner;
  String? _renderedProfile;
  final _accountSubscriptions = <StreamSubscription<String>>[];
  bool _checkingUpdatePrompt = false;
  String? _promptedVersion;

  bool get _incomingExpanded => _incoming.expanded && _incoming.count > 0;
  bool get _hasAccount =>
      !bind.isDisableAccount() &&
      !bind.isIncomingOnly() &&
      bind.mainGetLocalOption(key: 'access_token').isNotEmpty;
  bool get _settingsAvailable =>
      !bind.isDisableSettings() && !bind.isIncomingOnly();
  String? get _profile =>
      _hasAccount && _profileOwner == gFFI.userModel.userName.value
      ? _profileOwner
      : null;
  bool get _usingNativeHome => _legacy == null && _flutterHomeRoute == null;
  bool get _canAct =>
      _usingNativeHome && MdShell.available == true && !_routes.blocked;
  bool get _canUseMain => _canAct && !_lock.locked && !_incomingExpanded;
  bool get _canUseAssist =>
      _canUseMain && _profile == null && _devices.route.nav == MdNav.assist;

  static Future<bool> start() async {
    late final _MdSessionBootstrap bootstrap;
    var probing = false;
    try {
      if (!(isMacOS || isWindows) ||
          bind.mainGetLocalOption(key: 'md-native-core') != 'Y') {
        return false;
      }
      _guardIncomingLock = bind.isIncomingOnly();
      if (kBootArgs.isNotEmpty && kBootArgs.first == '--md-legacy-home') {
        kBootArgs = kBootArgs.sublist(1);
        await MdShell.releaseBootstrap(_startupTimeout);
        return false;
      }
      if (isWindows && bind.mainGetLocalOption(key: 'md-hide-flutter') == 'N') {
        return false;
      }
      probing = true;
      if (!await MdShell.probe().timeout(_startupTimeout)) return false;
      bootstrap = _MdSessionBootstrap();
      await bootstrap._settings.load().timeout(_startupTimeout);
      if (!await bootstrap._publish() || !MdShell.active.value) {
        await MdShell.releaseBootstrap(_startupTimeout);
        return false;
      }
    } catch (_) {
      debugPrint('Native main startup declined');
      if (probing) await MdShell.releaseBootstrap(_startupTimeout);
      return false;
    }

    _mdSessionBootstrap = bootstrap;
    runApp(App(bootstrapRecovery: bootstrap._recovery));
    try {
      rustDeskWinManager.setMethodHandler(bootstrap._onWindowCall);
      rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);
      MdShell.onEvent = bootstrap._onShellEvent;
      MdShell.onBootstrapFailure = () => unawaited(bootstrap._recover());
      windowManager.addListener(bootstrap);
      if (!bind.isIncomingOnly()) {
        unawaited(bootstrap._cachesReady.then((_) {
          if (bootstrap._legacy == null) MdDevices.instance.start();
        }).catchError((Object _) => bootstrap._recover()));
        MdRemoteSessions.instance.watch();
      }
      bootstrap._listen();
      MdUpdateModel.instance.addListener(bootstrap._onUpdate);
      bootstrap._startServerSettings();
      bootstrap._incoming.start();
      bootstrap._onUpdate();
    } catch (_) {
      debugPrint('Native main initialization failed');
      unawaited(bootstrap._recover());
    }
    await bootstrap._configureWindow();
    return true;
  }

  void _listen() {
    _lock.addListener(_onLockChange);
    _incoming.ticker.addListener(_tickIncoming);
    for (final source in _presentationSources) {
      source.addListener(_changed);
    }
    _setup.attach();
    if (isMacOS) _notice.start();
    _assistPoll = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _pollAssist(),
    );
    unawaited(_pollAssist());
    final user = gFFI.userModel;
    for (final source in [user.userName, user.displayName, user.avatar]) {
      _accountSubscriptions.add(
        source.listen((_) {
          if (_profile == null) _profileOwner = null;
          _changed();
        }),
      );
    }
  }

  List<Listenable> get _presentationSources => [
    _routes.revision,
    _lockCover,
    _incoming,
    if (isMacOS) _notice,
    _settings,
    _setup,
    MdServerSettings.instance,
    MdAccountNative.instance,
    MdDevices.instance,
    if (!bind.isIncomingOnly()) ...[
      MdRemoteSessions.instance,
      MdDevicePrefs.instance,
      MdDeviceActions.instance,
      MdWake.instance,
      MdWallpapers.instance,
      MdDeviceNative.instance,
    ],
    gFFI.serverModel.serverId,
    gFFI.serverModel.serverPasswd,
  ];

  void _startServerSettings() {
    if (bind.isIncomingOnly()) return;
    unawaited(
      _cachesReady.then((_) {
        if (!_lock.locked) MdServerSettings.instance.start();
      }).catchError((Object _) {
        if (_legacy == null) unawaited(_recover());
      }),
    );
  }

  void _onLockChange() {
    if (_lock.locked && MdNativeSettings.isOpen) {
      unawaited(mdNativeCall<bool>('settingsClose'));
    }
    _startServerSettings();
    _changed();
    _onUpdate();
  }

  Future<void> _pollAssist() async {
    if (_legacy != null || _lock.locked || _polling) return;
    _polling = true;
    try {
      await gFFI.serverModel.fetchID();
      if (_legacy != null) return;
      final stopped = mainGetBoolOptionSync(kOptionStopService);
      if (_serviceStopped != stopped) {
        _serviceStopped = stopped;
        _changed();
      }
    } catch (_) {
      unawaited(_recover());
    } finally {
      _polling = false;
    }
  }

  Map<String, Object?> _incomingInputs() =>
      _incoming.nativeInputs(expanded: _incomingExpanded, windows: isWindows);

  String _incomingKey(Map<String, Object?> inputs) =>
      jsonEncode([_incoming.nativeServerInstance, inputs]);

  Map<String, Object?> _request(Map<String, Object?>? assist, {MdNavState? route}) {
    final lock = _lockCover.state();
    return {
      'locale': MdI18n.current.name,
      'windows': isWindows,
      'incomingOnly': bind.isIncomingOnly(),
      'locked': _lock.locked,
      'unlocking': lock['busy'],
      'unlockFailed': lock.containsKey('error'),
      'assist': assist,
      'assistRevision': _assistRevision,
      'accountOpen': _profile != null,
      if (!bind.isIncomingOnly())
        'devices': {
          'page': (route ?? _devices.route).nav.name,
          'assistOpen': _devices.assistOpen,
        },
      if (!_lock.locked &&
          !_incomingExpanded &&
          !_routes.blocked &&
          _profile == null &&
          (route ?? _devices.route).nav == MdNav.portForward)
        'portForwardPeers': _devices.portForwardPeers.toList(),
      'settingsAvailable': _settingsAvailable,
      'lockAvailable': _lock.available,
      'updatePending': mdUpdatePending,
    };
  }

  Future<Object?> _readReport(Map<String, Object?> request) async {
    final reply = await mdNativeCall<String>(
      'nativeBootstrapReport',
      jsonEncode(request),
    ).timeout(_startupTimeout, onTimeout: () => null);
    return reply == null ? null : jsonDecode(reply);
  }

  Future<bool> _publish() async {
    final locked = _lock.locked;
    final outgoing = !bind.isIncomingOnly();
    final profile = locked ? null : _profile;
    final route = _devices.route;
    final scope = outgoing ? _devices.scope : '';
    final incoming = !locked && _incoming.count > 0 ? _incomingInputs() : null;
    final incomingKey = incoming == null ? null : _incomingKey(incoming);
    final setup = locked || profile != null || route.nav != MdNav.assist
        ? null
        : _setup.items();
    final assist = setup == null ? null : mdAssistNativeInputs(setup);
    final detail = locked || profile != null
        ? null
        : _devices.detailReport(route);
    final inputs =
        assist == null || _incomingExpanded || _routes.blocked
        ? null
        : jsonEncode(assist);
    if (_assistInputs != inputs || _assistRevision == 0) {
      _assistInputs = inputs;
      _assistRevision++;
    }
    final request = _request(assist);
    if (!locked && isMacOS && _notice.show) {
      request['serviceNotice'] = _notice.nativeInputs();
    }
    if (incoming != null) {
      request['incoming'] = incoming;
      if (_incomingExpanded) {
        request['incomingClock'] = _incoming.nativeClock(DateTime.now());
      }
    }
    final sentDetail = detail != null &&
        utf8.encode(jsonEncode(detail)).length <= 224 * 1024;
    var raw = await _readReport({
      ...request,
      if (sentDetail) 'detail': detail,
    });
    if (raw == null && sentDetail && !_dirty && _usingNativeHome) {
      raw = await _readReport(request);
    }
    if (!_usingNativeHome || locked != _lock.locked || _dirty) return true;
    if (outgoing && (route != _devices.route || scope != _devices.scope)) {
      _dirty = true;
      return true;
    }
    if (raw is! Map<String, dynamic> ||
        raw['on'] != true ||
        MdShell.available != true) {
      return false;
    }
    final blocked = _routes.blocked;
    final page = raw['page'];
    if (isWindows && locked && page is Map && page['kind'] == 'lock') {
      page['pinRequired'] = _lock.usesPin;
      if (page['pinRequired'] == true) page['pinLabel'] = tr('输入解锁 PIN');
    }
    if (isMacOS) {
      raw['windowTitle'] = getWindowName();
      final cover = raw['full'];
      if (locked && MdShell.swiftUIPages && cover is Map) {
        if (_lockCover.pinLabel case final String label) {
          cover['pinLabel'] = label;
        }
        if (_lockCover.pinError case final String error) {
          cover['error'] = error;
        }
      }
    }
    var showsProfile = false;
    if (profile != null && page is Map && page['kind'] == 'account') {
      if (_profile != profile) return true;
      raw['page'] = {
        ...mdAccountNative(profile, MdDevices.instance.accountPeers),
        if (MdShell.swiftUIPages) 'swiftUI': true,
      };
      showsProfile = true;
    } else if (inputs != null && !blocked && page is Map) {
      if (isMacOS && MdShell.swiftUIPages && setup != null) {
        page['remoteSetup'] = _setup.macChecklist(setup);
      }
      final device = page['device'];
      if (device is Map && device['temp'] == true) {
        device['code'] = gFFI.serverModel.serverPasswd.text;
      }
    }
    if (!locked && outgoing) {
      _devices.report(raw, route,
          eligible: !blocked && !_incomingExpanded, accountOpen: showsProfile,
          detail: detail);
      if (MdShell.swiftUIPages &&
          !showsProfile &&
          !_incomingExpanded &&
          route.nav == MdNav.allDevices) {
        final sessions = _incoming.nativeDeviceGridSessions();
        if (sessions != null) raw['deviceGridIncoming'] = sessions;
      }
    } else {
      _devices.suspend();
    }
    raw['blocked'] = blocked;
    raw['dim'] = _routes.dim;
    raw['hideFlutter'] = !blocked;
    var renderedIncoming = _renderedIncoming;
    if (incomingKey == null) {
      renderedIncoming = null;
    } else if (incomingKey != renderedIncoming?.inputs) {
      renderedIncoming = (revision: ++_incomingRevision, inputs: incomingKey);
    }
    if (renderedIncoming != null) {
      if (raw['full'] case {'kind': 'incoming', 'subtitle': final String subtitle}
          when isMacOS && MdShell.swiftUIPages && _incomingExpanded) {
        raw['banner'] = {
          'title': tr('本机被控中'),
          'subtitle': subtitle,
          'tooltip': tr('展开详情'),
        };
      }
      for (final key in ['banner', 'full']) {
        final surface = raw[key];
        if (surface is Map) {
          surface['bootstrapIncoming'] = true;
          surface['nativeCoreInputRevision'] = renderedIncoming.revision;
        }
      }
    }
    final accepted = await mdNativeCall<bool>(
      'shellUpdate',
      raw,
    ).timeout(_startupTimeout);
    if (accepted != true || MdShell.available != true) return false;
    if (!_usingNativeHome) return true;
    _renderedLock = locked;
    _renderedIncoming = renderedIncoming;
    _renderedTools = raw['tools'] as List? ?? const [];
    _renderedProfile = showsProfile ? profile : null;
    if (outgoing && !locked) _devices.applied(route, scope, raw);
    MdShell.flutterHidden.value = !blocked;
    MdShell.active.value = true;
    return true;
  }

  void _changed() {
    if (!_usingNativeHome) return;
    _dirty = true;
    if (!_rendering) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    _rendering = true;
    try {
      while (_dirty && _usingNativeHome) {
        _dirty = false;
        if (!await _publish()) {
          unawaited(_recover());
          break;
        }
      }
    } catch (_) {
      unawaited(_recover());
    } finally {
      _rendering = false;
    }
    _onUpdate();
  }

  void _tickIncoming() {
    if (!_lock.locked &&
        _incomingExpanded &&
        _renderedIncoming?.inputs == _incomingKey(_incomingInputs())) {
      MdShell.incomingTimers(_incoming.nativeTimers());
    }
  }

  Future<void> _configureWindow() async {
    final pendingLinks = <String>[];
    var readingInitial = true;
    final args = kBootArgs;
    kBootArgs = [];
    String? initial;
    try {
      linkStream.listen((link) {
        if (link == null) return;
        if (readingInitial) {
          pendingLinks.add(link);
        } else {
          handleLink(link);
        }
      }, onError: (Object _) => debugPrint('Desktop link delivery failed'));
      initial = await getInitialLink().timeout(_startupTimeout);
    } catch (_) {
      debugPrint('Initial desktop link unavailable');
    }
    try {
      final options = getHiddenTitleBarWindowOptions(
        isMainWindow: true,
        alwaysOnTop:
            bind.mainGetBuildinOption(key: 'main-window-always-on-top') == 'Y',
      );
      await windowManager.waitUntilReadyToShow(options).timeout(_startupTimeout);
      await windowManager.setOpacity(1).timeout(_startupTimeout);
      if (isWindows || isMacOS) {
        await restoreMyDeskMainWindow(timeout: _startupTimeout);
      } else {
        await restoreWindowPosition(WindowType.Main).timeout(_startupTimeout);
        await ensureMyDeskMinSize().timeout(_startupTimeout);
      }
      await windowManager
          .setResizable(!bind.isIncomingOnly())
          .timeout(_startupTimeout);
      await windowManager.setTitle(getWindowName()).timeout(_startupTimeout);
    } catch (_) {
      debugPrint('Native main window setup failed');
      unawaited(_recover());
    }
    try {
      final hide =
          (args.isEmpty ? null : _handleLaunch(args: args, cold: true)) ??
          (initial == null ? null : _handleLaunch(url: initial, cold: true)) ??
          false;
      if (hide && _legacy == null) {
        await windowManager.hide().timeout(_startupTimeout);
      } else {
        await windowOnTop(null).timeout(_startupTimeout);
        unawaited(mdResumeServiceOnLaunch());
      }
    } catch (_) {
      debugPrint('Native main window visibility change failed');
      unawaited(_recover());
    } finally {
      readingInitial = false;
      _windowReady.complete();
    }
    _onUpdate();
    // AppKit can expose the first URL via both the getter and the stream.
    if (initial != null) pendingLinks.removeWhere((link) => link == initial);
    for (final link in pendingLinks) {
      handleLink(link);
    }
  }

  bool? _handleLaunch({String? url, List<String>? args, bool cold = false}) {
    final link = url ?? (args != null && args.isNotEmpty ? args.first : null);
    if (link != null && isAppUriLink(link)) {
      final uri = Uri.tryParse(link);
      if (uri?.host == 'md-tray') {
        if (uri!.path == '/background') return true;
        unawaited(_openTrayAction(link));
        return false;
      }
      if (uri != null &&
          uri.authority.isEmpty &&
          uri.path.replaceAll('/', '').isEmpty) {
        if (!cold) unawaited(windowOnTop(null));
        return false;
      }
    } else if (url != null) {
      return null;
    }
    if (bind.isIncomingOnly()) return false;
    try {
      return handleUriLink(
        cmdArgs: args,
        uriString: url,
        onDesktopLaunchError: () => unawaited(_recover()),
      ) ? true : null;
    } catch (_) {
      debugPrint('Desktop connection link was invalid');
      return null;
    }
  }

  void handleLink(String url, {bool showUnmatched = false}) {
    unawaited(
      _windowReady.future.then((_) async {
        if (_handleLaunch(url: url) == null && showUnmatched) {
          await windowOnTop(null);
        }
      }).catchError((Object _) => _recover()),
    );
  }

  Future<void> _openTrayAction(String url) async {
    await _windowReady.future;
    await windowOnTop(null);
    mdHandleTrayLink(url, showWindow: false);
  }

  Future<dynamic> _onWindowCall(MethodCall call, int _) async {
    switch (call.method) {
      case kMdOpenLogin:
      case kMdOpenRelaySettings:
        await _windowReady.future;
        await windowOnTop(null);
        if (_lock.locked) return null;
        if (_legacy == null) {
          final context = globalKey.currentContext;
          if (context == null ||
              !_canUseMain ||
              await mdRemoteBlocked() ||
              !_canUseMain ||
              !context.mounted) {
            return null;
          }
          if (call.method == kMdOpenLogin &&
              !_hasAccount &&
              !bind.isDisableAccount() &&
              !bind.isIncomingOnly()) {
            await mdLogin();
          } else if (call.method == kMdOpenRelaySettings &&
              _settingsAvailable) {
            openMdRelaySettings(context);
          }
          return null;
        }
        await _legacy;
      case kWindowActionRebuild:
        _changed();
      case kWindowMainWindowOnTop:
        await _windowReady.future;
      case kWindowConnect:
        await _windowReady.future;
        if (bind.isIncomingOnly()) return null;
    }
    try {
      return await mdDispatchDesktopWindowCall(call);
    } catch (_) {
      debugPrint('Desktop window command failed');
      if (call.method == kWindowConnect) unawaited(_recover());
      return null;
    }
  }

  void _onShellEvent(String type, String? id, Object? value) {
    if (!_canAct) return;
    unawaited(
      _dispatchShellEvent(type, id, value).catchError((Object _) {
        debugPrint('Native main window action failed');
        if (id == 'connect') {
          unawaited(_recover());
          showToast(tr('连接失败'));
        }
      }),
    );
  }

  Future<void> _dispatchShellEvent(
    String type,
    String? id,
    Object? value,
  ) async {
    final context = globalKey.currentContext;
    if (context == null || !context.mounted) return;
    if (_lock.locked) {
      if (_renderedLock && type == 'page' && id == 'unlock') {
        await _lockCover.onEvent(context, id,
            enteredPin: value is String ? value : null);
      }
      return;
    }
    if (_renderedLock) return;
    if (type == 'bootstrapIncoming' && value is Map) {
      await _incomingAction(id, value);
    } else if (type == 'deviceGridIncoming' && id == 'disconnect') {
      bool current() =>
          context.mounted &&
          MdShell.swiftUIPages &&
          _canUseMain &&
          !bind.isIncomingOnly() &&
          _profile == null &&
          _renderedProfile == null &&
          _devices.route.nav == MdNav.allDevices;
      if (!current()) return;
      await _incoming.disconnectDeviceGridSessions(
          value, () async => await mdRemoteBlocked() || !current());
    } else if (type == 'tool' && id != null) {
      await _runTool(context, id, value);
    } else if (type == 'nativeCoreTopBarAction' && id != null &&
        id != 'peerMenu' && value is Map && _devices.acceptsTopBar(value)) {
      await _runTool(context, id, value['value'],
          stillCurrent: () => _devices.acceptsTopBar(value));
    } else if (type == 'notice' &&
        isMacOS &&
        _canUseMain &&
        _notice.show &&
        !_notice.busy) {
      if (id == 'reload') await _notice.reload();
      if (id == 'later') _notice.dismiss();
    } else if (type == 'nav' && id == 'settings' && _settingsAvailable) {
      await _runTool(context, 'menu', 1);
    } else if ((_canUseMain || (isWindows && _incomingExpanded && type == 'nav')) &&
        !bind.isIncomingOnly() && id != null &&
        _devices.sidebarEvent(type, id, value, accountOpen: _profile != null,
            navigate: (route) {
              if (isWindows && _incomingExpanded) _incoming.collapse();
              _profileOwner = null;
              _devices.go(route);
            })) {
      _changed();
    } else if (type == 'page' && _renderedProfile != null) {
      final owner = _renderedProfile;
      if (owner != _profile) return;
      await mdAccountNativeEvent(
        context,
        id,
        value,
        () async =>
            await mdRemoteBlocked() || !_canUseMain || owner != _profile,
      );
    } else if (type == 'portForward' && id != null && !bind.isIncomingOnly()) {
      await _devices.portForwardEvent(
        context, id, value,
        () => _canUseMain && _profile == null,
        _changed,
        (command) => _readReport({
          ..._request(null),
          'portForwardCommand': command,
        }),
      );
    } else if (type == 'nativeCoreAssistPageFallback' &&
        id != null &&
        value is Map) {
      await _assistAction(context, id, value);
    } else if (_canUseMain && _profile == null && !bind.isIncomingOnly()) {
      await _devices.pageEvent(context, type, id, value,
          () => _canUseMain && _profile == null, _changed,
          (detail, action, {route}) async {
            try {
              final accepted = await _readReport({
                ..._request(null, route: route), 'detail': detail, 'detailAction': action,
              });
              if (accepted is bool) return accepted;
            } catch (_) {
              debugPrint('Native device action validation failed');
            }
            unawaited(_recover());
            return false;
          });
    }
  }

  Future<void> _incomingAction(String? id, Map event) async {
    final rendered = _renderedIncoming;
    if (rendered == null ||
        rendered.revision != event['revision'] ||
        rendered.inputs != _incomingKey(_incomingInputs())) {
      return;
    }
    if (id == 'banner') {
      if (_incomingExpanded && isWindows) {
        _incoming.collapse();
      } else if (!_incomingExpanded) {
        _incoming.expand();
      }
    } else if (_incomingExpanded) {
      await _incoming.nativeEvent(
        id,
        event['value'],
        () async =>
            await mdRemoteBlocked() ||
            !_canAct ||
            _lock.locked ||
            !_incomingExpanded ||
            rendered != _renderedIncoming ||
            rendered.inputs != _incomingKey(_incomingInputs()),
      );
    }
  }

  bool _showsTool(String id, Object? value) {
    for (final tool in _renderedTools.whereType<Map>()) {
      if (tool['id'] != id) continue;
      final menu = tool['menu'];
      return menu is List
          ? menu.whereType<Map>().any(
              (item) =>
                  item['t'] == 'item' &&
                  item['id'] == value &&
                  item['enabled'] != false,
            )
          : value == null;
    }
    return false;
  }

  Future<void> _runTool(BuildContext context, String id, Object? value,
      {bool Function()? stillCurrent}) async {
    if (!_showsTool(id, value)) return;
    if (id == 'bootstrapHome') {
      if (isWindows && !bind.isIncomingOnly()) return _showFlutterHome(context);
      return _openLegacy();
    }
    if (isWindows && _canAct && !_lock.locked && _incomingExpanded) {
      _incoming.collapse();
    }
    if (id == 'refresh' && _canUseMain && !bind.isIncomingOnly()) {
      MdDevices.instance.refresh();
      return;
    }
    final accountScope = id == 'account' ? _devices.scope : null;
    if (!_canUseMain ||
        (accountScope != null && !_devices.renderedScopeIsCurrent) ||
        await mdRemoteBlocked() ||
        !_canUseMain ||
        !context.mounted ||
        stillCurrent?.call() == false ||
        (accountScope != null && accountScope != _devices.scope) ||
        !_showsTool(id, value)) {
      return;
    }
    switch (id) {
      case 'login'
          when !_hasAccount &&
              !bind.isDisableAccount() &&
              !bind.isIncomingOnly():
        await mdLogin();
        await MdDevices.instance.refreshAccount();
      case 'account' when _hasAccount:
        if (value == 1) {
          final username = gFFI.userModel.userName.value;
          if (username.isEmpty) return;
          _devices.go(MdNavState(MdNav.assist));
          _profileOwner = username;
          MdAccountNative.instance.enter(username);
          _changed();
        } else if (value == 2) {
          await mdConfirmLogOut(context);
        }
      case 'menu':
        switch (value) {
          case 1 when _settingsAvailable:
            await showMdSettings(context);
          case 2 when _settingsAvailable:
            openMdRelaySettings(context);
          case 3 when _lock.available:
            _lock.lock();
          case 4:
            await showMdCheckUpdate(context);
          case 5:
            await showMdAbout(context);
        }
    }
  }

  Future<void> _assistAction(BuildContext context, String id, Map event) async {
    final revision = event['revision'];
    final setup = _setup.items();
    final inputs = mdAssistNativeInputs(setup);
    bool current(Map<String, Object?> live) =>
        context.mounted &&
        _canUseAssist &&
        revision == _assistRevision &&
        _assistInputs == jsonEncode(live);
    if (!current(inputs)) return;
    final value = event['value'];
    final accepted = await _readReport({
      ..._request(inputs),
      'assistAction': {'id': id, 'value': value},
    });
    if (accepted is! bool) return _recover();
    if (accepted != true || !current(mdAssistNativeInputs(_setup.items()))) {
      return;
    }
    await mdAssistNativeEvent(
      context,
      id,
      value,
      () async =>
          await mdRemoteBlocked() ||
          !current(mdAssistNativeInputs(_setup.items())),
      _changed,
      setupItems: setup,
      canApplyService: () async =>
          !await mdRemoteBlocked() &&
          context.mounted &&
          _canUseAssist &&
          (inputs['serviceStopped'] ==
              mainGetBoolOptionSync(kOptionStopService)),
    );
  }

  void _onUpdate() {
    if (_legacy != null) return;
    if (_updatePending != mdUpdatePending) {
      _updatePending = mdUpdatePending;
      _changed();
    }
    if (_checkingUpdatePrompt ||
        !_windowReady.isCompleted ||
        !_canUseMain ||
        MdUpdateModel.instance.phase != MdUpdatePhase.ready) {
      return;
    }
    unawaited(_promptUpdate());
  }

  bool _updatePending = false;

  Future<void> _promptUpdate() async {
    _checkingUpdatePrompt = true;
    try {
      if (!await windowManager.isVisible()) return;
      await MdSheet.waitUntilIdle();
      final context = globalKey.currentContext;
      final update = MdUpdateModel.instance;
      if (context == null ||
          !context.mounted ||
          !_canUseMain ||
          update.phase != MdUpdatePhase.ready ||
          !await windowManager.isVisible() ||
          !_canUseMain ||
          !context.mounted ||
          MdSheet.busy) {
        return;
      }
      if (update.nativeUpdateEnabled) {
        if (!update.claimNativeUpdatePrompt()) return;
      } else if (_promptedVersion == update.latestVersion) {
        return;
      } else {
        _promptedVersion = update.latestVersion;
      }
      await showMdUpdateDialog(context);
    } catch (_) {
      debugPrint('Native main window update prompt failed');
    } finally {
      _checkingUpdatePrompt = false;
    }
  }

  Future<void> _showFlutterHome(BuildContext context) async {
    if (!_canAct || _lock.locked) return;
    final navigator = Navigator.of(context);
    final route = PageRouteBuilder<void>(
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, __, ___) =>
          const Scaffold(body: MyDeskHome(useNativeShell: false)),
    );
    _flutterHomeRoute = route;
    try {
      // Flutter's Windows embedder can transpose the surface dimensions when
      // resizing an empty frame. Build the home before resizing its HWND.
      final closed = navigator.push(route);
      await WidgetsBinding.instance.endOfFrame.timeout(_startupTimeout);
      if (!route.isActive || _legacy != null || _lock.locked) return;
      final accepted = await mdNativeCall<bool>('shellUpdate', const {
        'on': false,
      }).timeout(_startupTimeout);
      if (accepted != true || MdShell.available != true) return _recover();
      MdShell.flutterHidden.value = false;
      MdShell.active.value = false;
      await closed;
    } on TimeoutException {
      return _recover();
    } finally {
      if (route.isActive) navigator.removeRoute(route);
      _flutterHomeRoute = null;
      _changed();
    }
  }

  Future<void> _openLegacy() => _legacy ??= Future.microtask(_mountLegacy);

  Future<void> _mountLegacy() async {
    MdShell.onBootstrapFailure = null;
    MdShell.onEvent = null;
    _assistPoll?.cancel();
    windowManager.removeListener(this);
    MdUpdateModel.instance.removeListener(_onUpdate);
    try {
      _lock.removeListener(_onLockChange);
      _incoming.ticker.removeListener(_tickIncoming);
      for (final source in _presentationSources) {
        source.removeListener(_changed);
      }
      for (final subscription in _accountSubscriptions) {
        unawaited(subscription.cancel());
      }
      _setup.detach();
      if (!bind.isIncomingOnly()) MdRemoteSessions.instance.unwatch();
    } catch (_) {
      debugPrint('Native main listeners could not be released');
    }
    _devices.suspend();
    _assistInputs = null;
    _renderedIncoming = null;
    _renderedProfile = _profileOwner = null;
    _renderedTools = const [];
    await MdShell.releaseBootstrap(_startupTimeout);
    _recovery.value = true;
    if (bind.isIncomingOnly()) {
      try {
        await _windowReady.future;
        await windowManager.setMinimumSize(Size.zero).timeout(_startupTimeout);
        await windowManager
            .setSize(getIncomingOnlyHomeSize())
            .timeout(_startupTimeout);
      } catch (_) {
        debugPrint('Legacy incoming window could not restore its size');
      }
    }
    _startServerSettings();
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _recover() async {
    final mounted = _openLegacy();
    await _windowReady.future;
    try {
      await windowManager.setOpacity(1).timeout(_startupTimeout);
    } catch (_) {
      debugPrint('Main window recovery could not restore opacity');
    }
    try {
      await windowOnTop(null).timeout(_startupTimeout);
    } catch (_) {
      unawaited(mdNativeCall<void>('mainWindowFront'));
    }
    await mounted;
  }

  @override
  void onWindowFocus() {
    stateGlobal.isFocused.value = true;
    unawaited(rustDeskWinManager.registerActiveWindow(kWindowMainId));
    _onUpdate();
  }

  @override
  void onWindowBlur() => stateGlobal.isFocused.value = false;

  @override
  void onWindowMinimize() => stateGlobal.setMinimized(true);

  @override
  void onWindowRestore() => stateGlobal.setMinimized(false);

  @override
  void onWindowClose() async {
    if (_legacy != null) return;
    if (_flutterHomeRoute case final route?) {
      if (route.isCurrent) route.navigator?.pop();
      return;
    }
    try {
      await saveWindowPosition(WindowType.Main, flush: true);
    } catch (_) {
      debugPrint('Main window position could not be saved');
    }
    await windowManager.hide();
    await rustDeskWinManager.unregisterActiveWindow(kWindowMainId);
  }
}
