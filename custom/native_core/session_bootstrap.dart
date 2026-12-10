part of 'main.dart';

_MdSessionBootstrap? _mdSessionBootstrap;

bool get mdSessionBootstrapOwnsDispatcher => _mdSessionBootstrap != null;

bool mdSessionBootstrapHandleUrl(String url) {
  final bootstrap = _mdSessionBootstrap;
  if (bootstrap == null || !isAppUriLink(url)) return false;
  bootstrap.handleLink(url);
  return true;
}

class _MdSessionBootstrap with WindowListener {
  Future<void>? _legacy;
  final _windowReady = Completer<void>();

  static Future<bool> start() async {
    try {
      if (!(isMacOS || isWindows) ||
          (kBootArgs.isNotEmpty && kBootArgs.first == '--md-legacy-home') ||
          bind.mainGetLocalOption(key: 'md-native-core') != 'Y' ||
          MdAppLock.instance.locked ||
          bind.mainGetLocalOption(key: 'access_token').isNotEmpty ||
          bind.isIncomingOnly() ||
          !await MdShell.probe()) {
        return false;
      }
      final accepted = await mdNativeCall<bool>(
        'nativeBootstrapStart',
        MdI18n.current.index,
      );
      if (accepted != true || MdShell.available != true) {
        return false;
      }
    } catch (_) {
      debugPrint('Native main startup declined');
      return false;
    }

    final bootstrap = _MdSessionBootstrap();
    _mdSessionBootstrap = bootstrap;
    MdShell.onEvent = bootstrap._onShellEvent;
    MdShell.onBootstrapFailure = () => unawaited(bootstrap._openLegacy());
    rustDeskWinManager.setMethodHandler(bootstrap._onWindowCall);
    rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);
    windowManager.addListener(bootstrap);
    MdIncomingState.instance.addListener(bootstrap._onIncoming);
    MdIncomingState.instance.start();
    MdUpdateModel.instance.addListener(bootstrap._onUpdate);

    // desktop_multi_window registers its main dispatcher on this engine. Give
    // the view a first frame without mounting either Flutter home.
    _runApp('', const SizedBox.shrink(), MyTheme.currentThemeMode());
    MdServerSettings.instance.start();
    bootstrap._onUpdate();
    await bootstrap._configureWindow();
    return true;
  }

  Future<void> _configureWindow() async {
    final pendingLinks = <String>[];
    var readingInitial = true;
    linkStream.listen((link) {
      if (link == null) return;
      if (readingInitial) {
        pendingLinks.add(link);
      } else {
        handleLink(link);
      }
    }, onError: (Object _) => debugPrint('Desktop link delivery failed'));

    final args = kBootArgs;
    kBootArgs = [];
    String? initial;
    try {
      try {
        initial = await getInitialLink();
      } catch (_) {
        debugPrint('Initial desktop link unavailable');
      }
      final options = getHiddenTitleBarWindowOptions(
        isMainWindow: true,
        alwaysOnTop:
            bind.mainGetBuildinOption(key: 'main-window-always-on-top') == 'Y',
      );
      await windowManager.waitUntilReadyToShow(options);
      await restoreWindowPosition(WindowType.Main);
      await ensureMyDeskMinSize();
      await windowManager.setTitle(getWindowName());
      await windowManager.setOpacity(1);
    } catch (_) {
      debugPrint('Native main window setup failed');
      unawaited(_openLegacy());
    }
    try {
      final hide =
          (initial == null ? null : _handleLaunch(url: initial, cold: true)) ??
          _handleLaunch(args: args, cold: true) ??
          false;
      if (hide) {
        await windowManager.hide();
      } else {
        await windowOnTop(null);
        mdResumeServiceOnLaunch();
      }
    } catch (_) {
      debugPrint('Native main window visibility change failed');
      unawaited(_openLegacy());
    } finally {
      readingInitial = false;
      _windowReady.complete();
    }
    // AppKit can expose the first URL via both the getter and the stream.
    if (initial != null) pendingLinks.remove(initial);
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
      if (cold &&
          uri != null &&
          uri.authority.isEmpty &&
          uri.path.replaceAll('/', '').isEmpty) {
        return false;
      }
    } else if (url != null) {
      return null;
    }
    try {
      return handleUriLink(cmdArgs: args, uriString: url) ? true : null;
    } catch (_) {
      debugPrint('Desktop connection link was invalid');
      return null;
    }
  }

  void handleLink(String url) {
    unawaited(
      _windowReady.future.then((_) {
        _handleLaunch(url: url);
      }),
    );
  }

  Future<void> _openTrayAction(String url) async {
    await _windowReady.future;
    await windowOnTop(null);
    await _openLegacy();
    mdHandleTrayLink(url, showWindow: false);
  }

  Future<dynamic> _onWindowCall(MethodCall call, int _) async {
    switch (call.method) {
      case kMdOpenLogin:
      case kMdOpenRelaySettings:
        await _windowReady.future;
        await windowOnTop(null);
        await _openLegacy();
      case kWindowRefreshCurrentUser:
      case kWindowActionRebuild:
        if (_legacy == null) {
          unawaited(_openLegacy());
          return null;
        }
      case kWindowMainWindowOnTop:
        await _windowReady.future;
    }
    return mdDispatchDesktopWindowCall(call);
  }

  void _onShellEvent(String type, String? id, Object? value) {
    if (_legacy != null) return;
    if (type == 'tool' && id == 'bootstrapHome') {
      unawaited(_openLegacy());
    } else if (type == 'page' && id == 'connect' && value is String) {
      unawaited(_connect(value));
    }
  }

  Future<void> _connect(String peer) async {
    final context = globalKey.currentContext;
    if (_legacy != null || context == null || !context.mounted) return;
    try {
      await mdConnect(context, peer);
    } catch (_) {
      debugPrint('Native main window could not launch the session');
      showToast(tr('连接失败'));
    }
  }

  void _onIncoming() {
    if (MdIncomingState.instance.count > 0) unawaited(_openLegacy());
  }

  void _onUpdate() {
    if (MdUpdateModel.instance.phase == MdUpdatePhase.ready) {
      unawaited(_openLegacy());
    }
  }

  Future<void> _openLegacy() => _legacy ??= _mountLegacy();

  Future<void> _mountLegacy() async {
    await _windowReady.future;
    MdShell.onBootstrapFailure = null;
    MdShell.onEvent = null;
    MdIncomingState.instance.removeListener(_onIncoming);
    MdUpdateModel.instance.removeListener(_onUpdate);
    try {
      await _loadMainCaches();
    } catch (_) {
      debugPrint('Main window could not load its caches');
    }
    windowManager.removeListener(this);
    await mdNativeCall<bool>('shellUpdate', const {'on': false});
    runApp(App());
    await WidgetsBinding.instance.endOfFrame;
  }

  @override
  void onWindowFocus() {
    stateGlobal.isFocused.value = true;
    unawaited(rustDeskWinManager.registerActiveWindow(kWindowMainId));
  }

  @override
  void onWindowBlur() => stateGlobal.isFocused.value = false;

  @override
  void onWindowMinimize() => stateGlobal.setMinimized(true);

  @override
  void onWindowRestore() => stateGlobal.setMinimized(false);

  @override
  void onWindowClose() async {
    await saveWindowPosition(WindowType.Main);
    await windowManager.hide();
    await rustDeskWinManager.unregisterActiveWindow(kWindowMainId);
  }
}
