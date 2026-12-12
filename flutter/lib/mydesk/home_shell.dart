// macOS: the home's native sidebar and top bar (custom/macos/md_shell.swift).
// Builds the shell state from the same models the Flutter sidebar/top bar
// use and runs what the native side reports clicked.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show getWindowName, gFFI, isMacOS, isWindows;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'account.dart';
import 'account/profile.dart' show mdAvatarImage;
import 'brand.dart';
import 'devices.dart';
import 'devices/device_groups.dart' show MdDevicePrefs;
import 'devices/device_actions.dart' show MdDeviceActions, mdPeerOnline;
import 'home.dart';
import 'i18n/i18n.dart';
import 'native/md_coalesced_callback.dart';
import 'native/md_native.dart';
import 'native/md_ui_style.dart';
import 'package:flutter_hbb/common.dart' as ui_feedback show showToast;
import 'native/md_shell.dart';
import 'pages/all_devices_page.dart'
    show
        mdAllDevicesNative,
        mdAllDevicesNativeEvent,
        mdDeviceGridEvent,
        mdDeviceGridLocal,
        mdDeviceGridTools,
        mdDeviceGridWakes;
import 'pages/account_page.dart'
    show MdAccountNative, mdAccountNative, mdAccountNativeEvent;
import 'pages/assist_page.dart' show mdAssistNative, mdAssistNativeEvent;
import 'pages/device_page_native.dart'
    show MdDeviceNative, mdDeviceNative, mdDeviceNativeEvent;
import 'pages/windows_device_menu.dart';
import 'pages/favorites_page.dart'
    show mdFavoritesNative, mdFavoritesNativeEvent;
import 'pages/server_settings_page.dart'
    show mdSettingsMenuNative, mdSettingsMenuRun;
import 'remote_sessions/remote_sessions.dart';
import 'server_config.dart' show MdServerSettings;
import 'settings/settings_model.dart' show MdSettings;
import 'tools/port_forward_home.dart' show MdPortForwardHome;
import 'widgets/setup_cards.dart' show MdSetupState;
import 'security/app_lock.dart';
import 'security/lock_native.dart';
import 'update.dart' show mdUpdatePending;
import 'updater/update_model.dart';
import 'wake/wake_model.dart' show MdWake;
import 'wallpaper/wallpaper_service.dart' show MdWallpapers;
import 'widgets/incoming_banner.dart' show MdIncomingNative, MdIncomingState;
import 'widgets/service_reload_notice.dart' show MdServiceReload;
import 'widgets/top_bar.dart' show mdPeerMenuItems, mdPeerMenuRun;
import 'account/md_login_sheet.dart';

typedef _MdNativeCoreContext = ({MdLang locale, String selected, bool open});

/// The page shown for [s] (account falls back to assist when logged out),
/// its peer and its top-bar title. Shared with the Flutter top bar.
({MdNav page, Peer? peer, String title}) mdHomePage(MdNavState s) {
  final username = s.nav == MdNav.account ? gFFI.userModel.userName.value : '';
  final page =
      s.nav == MdNav.account && username.isEmpty ? MdNav.assist : s.nav;
  Peer? peer;
  final String title;
  switch (page) {
    case MdNav.device:
      peer = s.deviceId == null ? null : MdDevices.instance.byId(s.deviceId!);
      title = peer == null ? '' : mdDisplayName(peer);
    case MdNav.allDevices:
      title = tr('全部设备');
    case MdNav.assist:
      title = tr('远程协助');
    case MdNav.favorites:
      title = tr('收藏设备');
    case MdNav.portForward:
      title = tr('端口映射');
    case MdNav.account:
      title = tr('我的');
    case MdNav.settings:
      title = '';
  }
  return (page: page, peer: peer, title: title);
}

mixin MdHomeShell<T extends StatefulWidget> on State<T> {
  MdNavState get shellNav;
  void shellGo(MdNavState s);
  void shellOpenSettings();

  /// The native sidebar and top bar are on; build only the page body.
  bool get shellOn => MdShell.available == true && MdShell.active.value;

  /// The page itself is native too (macOS: custom/macos/md_shell.swift;
  /// Windows: custom/windows/md_winui/md_pages.cpp).
  bool shellNativePage(MdNavState s) {
    if (MdShell.available != true || !(isMacOS || isWindows)) return false;
    if (isWindows && bind.mainGetLocalOption(key: 'md-hide-flutter') == 'N') {
      return false;
    }
    final current = mdHomePage(s);
    return current.page == MdNav.allDevices ||
        current.page == MdNav.favorites ||
        current.page == MdNav.assist ||
        current.page == MdNav.account ||
        (current.page == MdNav.device && current.peer != null);
  }

  /// Lock screen or the expanded being-controlled view: the Flutter view
  /// takes the whole window.
  bool get shellFullWindow {
    final incoming = MdIncomingState.instance;
    return MdAppLock.instance.locked ||
        (incoming.expanded && incoming.count > 0);
  }

  static const _maxSidebarDevices = 8;
  static bool? _nativeCoreOptIn;
  static int _lastNativeCoreRevision = 0;
  int _nativeCoreRevision = 0;
  _MdNativeCoreContext? _nativeCoreContext;
  // A hidden sidebar cannot be expanded. Keep its remembered state for
  // Classic, but allow Gallery navigation in both the view and Rust guards.
  bool _sectionOpen(String id) =>
      (MdUiStyle.instance.selected == 'gallery' &&
          const {MdNav.allDevices, MdNav.assist, MdNav.favorites, MdNav.portForward}
              .contains(shellNav.nav) &&
          !MdServiceReload.instance.show) ||
      _open[id]!;

  final _open = {'devices': true, 'assist': true};
  final _subs = <StreamSubscription<dynamic>>[];
  late final List<Listenable> _sources = [
    MdUiStyle.instance,
    MdDevices.instance,
    MdIncomingState.instance,
    MdAppLock.instance,
    MdLockNative.instance,
    MdRemoteSessions.instance,
    MdServiceReload.instance,
    MdUpdateModel.instance,
    MdShellRouteObserver.instance.revision,
    MdDevicePrefs.instance,
    MdDeviceActions.instance,
    MdWake.instance,
    MdWallpapers.instance,
    MdDeviceNative.instance,
    gFFI.serverModel,
    MdSettings.instance,
    MdServerSettings.instance,
    MdSetupState.instance,
    MdAccountNative.instance,
  ];

  /// The native page on screen (page + account), for enter/leave work.
  String? _shown;
  final _windowsDeviceMenu = MdWindowsDeviceMenu();
  ({String scope, String? legacyToken})? _deviceGridScope;

  ({String scope, String? legacyToken}) get _liveDeviceGridScope {
    final scope = MdNativeAccountData.scope;
    return scope.isNotEmpty
        ? (scope: scope, legacyToken: null)
        : (
            scope: gFFI.userModel.userName.value,
            legacyToken: bind.mainGetLocalOption(key: 'access_token'),
          );
  }

  void _showNative(MdNav? page) {
    final username = gFFI.userModel.userName.value;
    final key = page == null
        ? null
        : page == MdNav.account
            ? '${page.name}:$username'
            : page.name;
    if (key == _shown) return;
    final was = _shown;
    _shown = key;
    // MdSetupState polls only while the native 开始协助 page shows.
    if (was == MdNav.assist.name) MdSetupState.instance.detach();
    if (page == MdNav.assist) {
      MdSetupState.instance.attach();
      MdSettings.instance.load();
    }
    if (page == MdNav.account) MdAccountNative.instance.enter(username);
  }

  late final _reportUpdate = MdCoalescedCallback(() {
    if (mounted) _report();
  });
  List<MdNativeMenuItem> _peerItems = const [];
  bool _sentWinAvatar = false;

  void shellInit() {
    if (MdShell.available == false) return;
    MdShell.probe().then((ok) {
      if (!ok || !mounted) return;
      if (isMacOS && _nativeCoreOptIn == null) {
        try {
          _nativeCoreOptIn =
              bind.mainGetLocalOption(key: 'md-native-core') == 'Y';
        } catch (_) {
          _nativeCoreOptIn = false;
        }
      }
      if (isWindows || MdShell.swiftUIPages) MdUiStyle.instance.load();
      MdShell.onEvent = _onEvent;
      for (final source in _sources) {
        source.addListener(shellChanged);
      }
      MdIncomingState.instance.ticker.addListener(_incomingTick);
      MdRemoteSessions.instance.watch();
      MdServiceReload.instance.start();
      final user = gFFI.userModel;
      for (final value in [user.userName, user.displayName, user.avatar]) {
        _subs.add(value.listen((_) => shellChanged()));
      }
      // The native side rejected the state: rebuild with the Flutter shell.
      _subs.add(MdShell.active.listen((on) {
        if (!mounted) return;
        if (isMacOS) {
          if (on) {
            shellChanged();
          } else {
            if (_nativeCoreOptIn == true) _trackNativeCoreContext(null);
            _showNative(null);
          }
        }
        setState(() {});
      }));
      setState(() {});
      shellChanged();
    });
  }

  void shellDispose() {
    if (_subs.isEmpty) return;
    MdShell.onEvent = null;
    for (final source in _sources) {
      source.removeListener(shellChanged);
    }
    MdIncomingState.instance.ticker.removeListener(_incomingTick);
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    MdRemoteSessions.instance.unwatch();
    _showNative(null);
    if (_nativeCoreOptIn == true) _trackNativeCoreContext(null);
    MdShell.off();
  }

  /// Hide the (transparent) Flutter view while a native page fills the
  /// content area and nothing Flutter is up (dialogs, popovers, forms):
  /// clicks, scrolling and the cursor then go straight to the native views.
  /// Local option md-hide-flutter=N keeps it visible.
  bool _hideFlutter(MdShellRouteObserver routes, {bool native = true}) {
    final hide = native &&
        !routes.blocked &&
        bind.mainGetLocalOption(key: 'md-hide-flutter') != 'N';
    // macOS and Windows publish flutterHidden once the native side accepts.
    if (!isMacOS && !isWindows) MdShell.flutterHidden.value = hide;
    return hide;
  }

  /// The expanded being-controlled view is rendered natively (macOS full-window
  /// overlay; Windows page-area overlay).
  bool get shellIncomingNative {
    final incoming = MdIncomingState.instance;
    if (MdAppLock.instance.locked || !incoming.expanded || incoming.count <= 0) {
      return false;
    }
    if (isWindows && bind.mainGetLocalOption(key: 'md-hide-flutter') == 'N') {
      return false;
    }
    return (MdLockNative.supported || isWindows) && mdNativeIncomingAvailable;
  }

  /// The expanded being-controlled page shows running timers.
  void _incomingTick() {
    if (shellOn && shellIncomingNative && !MdLockNative.showing) {
      MdShell.incomingTimers(MdIncomingState.instance.nativeTimers());
    }
  }

  /// Re-sends the state after the current burst of changes.
  void shellChanged() {
    if (_nativeCoreOptIn == true) {
      _trackNativeCoreContext(_liveNativeCoreContext());
    }
    if (MdShell.available == true) _reportUpdate.schedule();
  }

  _MdNativeCoreContext? _liveNativeCoreContext() {
    if (MdShell.available != true ||
        MdShellRouteObserver.instance.blocked ||
        shellFullWindow) {
      return null;
    }
    return (
      locale: MdI18n.current,
      selected: switch (shellNav.nav) {
        MdNav.assist => 'assist',
        MdNav.favorites => 'favorites',
        _ => 'other',
      },
      open: _sectionOpen('assist'),
    );
  }

  void _trackNativeCoreContext(_MdNativeCoreContext? context) {
    if (context == _nativeCoreContext) return;
    _nativeCoreContext = context;
    _nativeCoreRevision = ++_lastNativeCoreRevision;
  }

  bool _acceptNativeCoreNavigation(String? id, Object? revision) {
    if (_nativeCoreOptIn != true ||
        !shellOn ||
        (id != 'assist' && id != 'favorites') ||
        revision is! int ||
        revision != _nativeCoreRevision) {
      return false;
    }
    final live = _liveNativeCoreContext();
    return live != null && live.open && live == _nativeCoreContext;
  }

  void _report() {
    if (MdShell.available != true) return;
    final nativeCore = _nativeCoreOptIn == true
        ? _liveNativeCoreContext()
        : null;
    if (_nativeCoreOptIn == true) _trackNativeCoreContext(nativeCore);
    final native = shellNativePage(shellNav) && !shellFullWindow;
    if (shellOn) _showNative(native ? mdHomePage(shellNav).page : null);
    final routes = MdShellRouteObserver.instance;
    final deviceMenu = _windowsDeviceMenu.report(
      active: isWindows &&
          MdUiStyle.instance.selected != 'classic' &&
          shellOn &&
          native &&
          shellNav.nav == MdNav.allDevices &&
          !routes.blocked &&
          !routes.hasWindowModal &&
          !MdLockNative.showing &&
          !shellIncomingNative,
    );
    if (isWindows && routes.hasWindowModal) {
      MdShell.off(showFlutterShell: true);
      return;
    }
    if (MdLockNative.showing) {
      // Native lock cover over the whole window (no sidebar or top bar).
      MdShell.update({
        'on': true,
        'blocked': routes.blocked,
        'dim': routes.dim,
        'full': MdLockNative.instance.state(inlinePin: MdShell.swiftUIPages),
        'hideFlutter': _hideFlutter(routes),
      });
      return;
    }
    if (shellIncomingNative) {
      MdShell.update({
        'on': true,
        'blocked': routes.blocked,
        'dim': routes.dim,
        'full': MdIncomingState.instance.nativePage(),
        'hideFlutter': _hideFlutter(routes),
      });
      return;
    }
    if (shellFullWindow) {
      MdShell.off();
      return;
    }
    final current = mdHomePage(shellNav);
    final peer = current.peer;
    final swiftUIGrid =
        native && current.page == MdNav.allDevices && MdShell.swiftUIPages &&
        MdUiStyle.instance.selected != 'classic';
    _deviceGridScope = swiftUIGrid ? _liveDeviceGridScope : null;
    final barPeer = isWindows && !native ? null : peer;
    _peerItems = barPeer == null ? const [] : mdPeerMenuItems(barPeer);
    if (isWindows) {
      final user = gFFI.userModel;
      final avatarImg = user.userName.value.trim().isEmpty
          ? null
          : mdAvatarImage(user.avatar.value);
      if (avatarImg is MemoryImage) {
        MdShell.image('avatar', avatarImg.bytes);
        _sentWinAvatar = true;
      } else if (_sentWinAvatar) {
        MdShell.image('avatar', Uint8List(0));
        _sentWinAvatar = false;
      }
    }
    final incoming = MdIncomingState.instance;
    final incomingSessions =
        swiftUIGrid ? incoming.nativeDeviceGridSessions() : null;
    final reload = MdServiceReload.instance;
    MdShell.update({
      'on': true,
      'blocked': routes.blocked,
      'dim': routes.dim,
      if (nativeCore != null)
        'nativeCore': {
          'revision': _nativeCoreRevision,
          'locale': nativeCore.locale.name,
          'selected': nativeCore.selected,
          'open': nativeCore.open,
        },
      if (incoming.count > 0)
        'banner': {
          'title': tr('本机被控中'),
          'subtitle': tr('当前有 {0} 台设备正在控制此电脑', [incoming.count]),
          'tooltip': tr('展开详情'),
        },
      if (reload.show)
        'notice': {
          'title': tr('后台服务需要更新'),
          'body': tr('刚安装了新版本，后台服务还在运行旧版本。更新后登录界面远控、设置同步等功能才会正常。需要输入一次电脑密码。'),
          'reload': reload.busy ? tr('正在更新…') : tr('立即更新'),
          'later': tr('稍后'),
          'busy': reload.busy,
        },
      if (MdUiStyle.instance.selected != null) 'uiStyle': MdUiStyle.instance.selected,
      'sections': _sections(),
      // UU Windows pins 设置 at the bottom of the sidebar (Mac: ≡ menu).
      if (isWindows)
        'settings': {
          'label': tr('设置'),
          'selected': current.page == MdNav.settings,
        },
      if (isWindows) 'appName': mdAppName,
      if (isMacOS)
        'windowTitle': MdI18n.current == MdLang.zhCN ? getWindowName() : mdAppName,
      'bar': {
        if (isWindows) ...{
          'minimize': tr('最小化'),
          'close': tr('关闭'),
        },
        'title': isWindows && !native && current.page == MdNav.device
            ? ''
            : current.title,
        if (barPeer != null) ...{
          'status': mdPeerOnline(barPeer) ? 'online' : 'offline',
          'statusText': mdPeerOnline(barPeer) ? tr('在线') : tr('离线'),
          'dim': !barPeer.online,
          'peerMenu': mdNativeMenuNodes(_peerItems),
          'peerMenuTooltip': tr('更多操作'),
        },
      },
      'tools': _tools(),
      if (native && current.page == MdNav.allDevices) ...{
        if (MdShell.swiftUIPages || isWindows) ...{
          'deviceGridWakes': mdDeviceGridWakes(),
          'deviceGridLocal': mdDeviceGridLocal(),
        },
        if (swiftUIGrid) 'deviceGridTools': mdDeviceGridTools(),
        if (incomingSessions != null) 'deviceGridIncoming': incomingSessions,
      },
      if (deviceMenu != null) 'deviceGridMenu': deviceMenu,
      if (native) 'page': _page(current.page, peer),
      'hideFlutter': _hideFlutter(routes, native: native),
    });
  }

  Map<String, Object?> _page(MdNav page, Peer? peer) {
    switch (page) {
      case MdNav.device when peer != null:
        return {
          ...mdDeviceNative(peer),
          if (MdShell.swiftUIPages) 'swiftUI': true,
        };
      case MdNav.favorites:
        return {
          ...mdFavoritesNative(),
          if (MdShell.swiftUIPages)
            'swiftUI': {'online': tr('在线'), 'offline': tr('离线')},
        };
      case MdNav.assist:
        return mdAssistNative();
      case MdNav.account:
        return {
          ...mdAccountNative(
              gFFI.userModel.userName.value, MdDevices.instance.accountPeers),
          if (MdShell.swiftUIPages) 'swiftUI': true,
        };
      default:
        return mdAllDevicesNative(MdDevices.instance.all);
    }
  }

  List<Map<String, Object>> _sections() {
    final s = shellNav;
    final sessions = MdRemoteSessions.instance;
    return [
      {
        'id': 'devices',
        'title': tr('我的设备'),
        'symbol': 'macbook.and.iphone',
        'fallback': 'desktopcomputer',
        'open': _sectionOpen('devices'),
        'items': [
          for (final p in MdDevices.instance.sidebar.take(_maxSidebarDevices))
            {
              'id': 'device:${p.id}',
              'kind': 'device',
              'label': mdDisplayName(p),
              'online': p.online,
              'dim': !p.online,
              'symbol': mdPlatformSymbol(p),
              'fallback': 'desktopcomputer',
              'selected': s.nav == MdNav.device && s.deviceId == p.id,
              'badge': sessions.countOf(p.id),
              'badgeTooltip': tr('{0} 个远程连接', [sessions.countOf(p.id)]),
            },
          {
            'id': 'all',
            'kind': 'grid',
            'label': tr('全部设备'),
            'selected': s.nav == MdNav.allDevices,
          },
        ],
      },
      {
        'id': 'assist',
        'title': tr('远程协助'),
        'symbol': 'person.2',
        'open': _sectionOpen('assist'),
        'items': [
          {
            'id': 'assist',
            'kind': 'tile',
            'label': tr('开始协助'),
            'symbol': 'person.line.dotted.person.fill',
            'fallback': 'person.2.fill',
            'selected': s.nav == MdNav.assist,
          },
          {
            'id': 'favorites',
            'kind': 'tile',
            'label': tr('收藏设备'),
            'symbol': 'bookmark.fill',
            'selected': s.nav == MdNav.favorites,
          },
        ],
      },
    ];
  }

  List<Map<String, Object>> _tools() {
    final user = gFFI.userModel;
    final username = user.userName.value.trim();
    return [
      {'id': 'refresh', 'symbol': 'arrow.clockwise', 'tooltip': tr('刷新设备')},
      if (!bind.isDisableAccount())
        username.isEmpty
            ? {
                'id': 'login',
                'symbol': 'person.crop.circle',
                'tooltip': tr('登录'),
              }
            : {
                'id': 'account',
                'symbol': 'person.crop.circle.fill',
                'tooltip': user.accountLabelWithHandle,
                'menu': [
                  {
                    't': 'item',
                    'id': 0,
                    'label': user.accountLabelWithHandle,
                    'enabled': false,
                  },
                  {'t': 'sep'},
                  {
                    't': 'item',
                    'id': 1,
                    'label': tr('个人中心'),
                    'symbol': 'person.crop.circle',
                  },
                  {
                    't': 'item',
                    'id': 2,
                    'label': tr('退出登录'),
                    'symbol': 'rectangle.portrait.and.arrow.right',
                  },
                ],
              },
      {
        'id': 'menu',
        'symbol': 'line.3.horizontal',
        'tooltip': tr('菜单'),
        if (mdUpdatePending) 'badge': true,
        'menu': [...mdSettingsMenuNative(), ...MdUiStyle.instance.menu],
      },
    ];
  }

  Future<void> _onEvent(String type, String? id, Object? value) async {
    if (!mounted) return;
    if (MdLockNative.showing) {
      if (type == 'page') {
        await MdLockNative.instance
            .onEvent(context, id, enteredPin: value is String ? value : null);
      }
      return;
    }
    if (shellIncomingNative) {
      if (type == 'page') {
        await MdIncomingState.instance.nativeEvent(id, value, mdRemoteBlocked);
        return;
      }
      if (!isWindows) return;
      if (type == 'banner') {
        MdIncomingState.instance.collapse();
        return;
      }
      if (type == 'nav' || type == 'tool' || type == 'peerMenu') {
        MdIncomingState.instance.collapse();
      }
    }
    if (isWindows &&
        id == 'wakeDevice' &&
        (shellNav.nav != MdNav.allDevices ||
            !shellOn ||
            !shellNativePage(shellNav) ||
            shellFullWindow ||
            MdShellRouteObserver.instance.blocked)) {
      return;
    }
    switch (type) {
      case 'nativeCoreNavigate' when _acceptNativeCoreNavigation(id, value):
      case 'homeNav'
          when MdShell.swiftUIPages &&
              (id == 'all' || id == 'assist' || id == 'favorites'):
      case 'nav':
        if (id == null) return;
        if (isWindows && id == 'settings') {
          await _onTool('menu', 1);
          return;
        }
        if (id.startsWith('device:')) {
          shellGo(MdNavState(MdNav.device, id.substring('device:'.length)));
        } else {
          final nav = {
            'all': MdNav.allDevices,
            'assist': MdNav.assist,
            'favorites': MdNav.favorites,
            'settings': MdNav.settings,
          }[id];
          if (nav != null) shellGo(MdNavState(nav));
        }
      case 'toggle':
        if (id != null && _open.containsKey(id)) {
          _open[id] = !_open[id]!;
          shellChanged();
        }
      case 'banner':
        MdIncomingState.instance.expand();
      case 'deviceGridIncoming' when MdShell.swiftUIPages && id == 'disconnect':
        bool current() =>
            mounted &&
            shellOn &&
            _deviceGridScope != null &&
            shellNav.nav == MdNav.allDevices &&
            shellNativePage(shellNav) &&
            !shellFullWindow &&
            !MdLockNative.showing &&
            !MdShellRouteObserver.instance.blocked;
        if (!current()) return;
        await MdIncomingState.instance.disconnectDeviceGridSessions(
            value, () async => await mdRemoteBlocked() || !current());
      case 'notice':
        if (id == 'reload') unawaited(MdServiceReload.instance.reload());
        if (id == 'later') MdServiceReload.instance.dismiss();
      case 'peerMenu':
        final peer = mdHomePage(shellNav).peer;
        final index = value is int ? value : -1;
        if (peer == null || index < 0 || index >= _peerItems.length) return;
        await mdPeerMenuRun(context, peer, _peerItems[index].value,
            () => shellGo(const MdNavState(MdNav.allDevices)));
        shellChanged();
      case 'tool':
        await _onTool(id, value is int ? value : null);
      case 'windowsDeviceMenu' when isWindows && id == 'run':
        final nav = shellNav;
        await _windowsDeviceMenu.run(
          context,
          value,
          () =>
              mounted &&
              nav.nav == MdNav.allDevices &&
              nav == shellNav &&
              shellOn &&
              shellNativePage(nav) &&
              !shellFullWindow &&
              !MdLockNative.showing &&
              !shellIncomingNative &&
              !MdShellRouteObserver.instance.blocked &&
              !MdShellRouteObserver.instance.hasWindowModal,
          shellChanged,
        );
      case 'page' when id == 'reloadLocal' && MdShell.swiftUIPages:
        bind.mainLoadRecentPeers();
        bind.mainLoadFavPeers();
      case 'page'
          when MdShell.swiftUIPages &&
              (id == 'shareLocalDevice' || id == 'deviceGridTool'):
        final nav = shellNav;
        final scope = _deviceGridScope;
        await mdDeviceGridEvent(
          context,
          id,
          value,
          () =>
              mounted &&
              nav.nav == MdNav.allDevices &&
              nav == shellNav &&
              shellOn &&
              shellNativePage(nav) &&
              !shellFullWindow &&
              !MdShellRouteObserver.instance.blocked &&
              scope != null &&
              scope == _deviceGridScope &&
              scope == _liveDeviceGridScope,
        );
      case 'page' when mdHomePage(shellNav).page == MdNav.device:
        final peer = mdHomePage(shellNav).peer;
        if (peer != null) {
          await mdDeviceNativeEvent(context, peer, id, value, mdRemoteBlocked);
        }
      case 'page' when mdHomePage(shellNav).page == MdNav.account:
        await mdAccountNativeEvent(context, id, value, mdRemoteBlocked);
      case 'page' when mdHomePage(shellNav).page == MdNav.assist:
        await mdAssistNativeEvent(
            context, id, value, mdRemoteBlocked, shellChanged);
      case 'page' when mdHomePage(shellNav).page == MdNav.favorites:
        await mdFavoritesNativeEvent(
            context, id, value, (p) => shellGo(MdNavState(MdNav.device, p.id)));
      case 'page':
        mdAllDevicesNativeEvent(
            context, id, value, (p) => shellGo(MdNavState(MdNav.device, p.id)));
    }
  }

  Future<void> _onTool(String? id, int? value) async {
    if (id == 'refresh') {
      MdDevices.instance.refresh();
      return;
    }
    // Same rule as mdRemoteConfigGuard: a controller may not change this
    // machine's account or settings.
    if (await mdRemoteBlocked() || !mounted) return;
    switch (id) {
      case 'login':
        await mdLogin();
        await MdDevices.instance.refreshAccount();
      case 'account':
        if (value == 1) shellGo(const MdNavState(MdNav.account));
        if (value == 2) await mdConfirmLogOut(context);
      case 'menu':
        if (value == null) return;
        final style = MdUiStyle.instance.target(value);
        if (style == null) {
          mdSettingsMenuRun(context, value, shellOpenSettings);
          return;
        }
        if (shellFullWindow || MdLockNative.showing ||
            MdShellRouteObserver.instance.blocked || !shellOn) {
          return;
        }
        try {
          await MdUiStyle.instance.select(style);
        } catch (_) {
          if (mounted) ui_feedback.showToast(tr('设置保存失败，请重试。'));
        }
    }
  }
}
