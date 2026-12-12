// MyDesk desktop home: sidebar navigation + top bar + content pages.
// Hosted inside upstream DesktopHomePage (which keeps its lifecycle logic:
// permission checks, service start, deep links), see custom/apply.py hook.
import 'security/app_lock.dart';
import 'security/lock_native.dart';
import 'widgets/lock_view.dart';
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' show min;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show gFFI, isWin10, restoreWindowPosition;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/utils/multi_window_manager.dart' show WindowType;
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

import 'devices.dart';
import 'theme.dart';
import 'windows_ui_font.dart';
import 'pages/account_page.dart';
import 'pages/all_devices_page.dart';
import 'pages/assist_page.dart';
import 'pages/device_page.dart';
import 'pages/favorites_page.dart';
import 'pages/server_settings_page.dart';
import 'settings/settings_native.dart' show MdNativeSettings;
import 'settings/settings_page.dart';
import 'widgets/service_reload_notice.dart';
import 'widgets/incoming_banner.dart';
import 'widgets/sidebar.dart';
import 'widgets/top_bar.dart';
import 'update.dart';
import 'updater/update_model.dart';
import 'i18n/i18n.dart';
import 'widgets/caption_button.dart' show MdWindowCaptions;
import 'widgets/drag_area.dart';
import 'brand.dart';
import 'home_shell.dart';
import 'native/md_shell.dart' show MdShell;
import 'widgets/remote_config_guard.dart';

final mdMainWindowSize =
    Platform.isWindows ? const Size(932, 686) : const Size(920, 680);
const _macSwiftUIHomeSize = Size(1280, 800);

Future<bool> _usesMacSwiftUIHome() async =>
    Platform.isMacOS &&
    !bind.isIncomingOnly() &&
    (MdShell.available ?? await MdShell.probe()) &&
    MdShell.swiftUIPages;

Future<void> ensureMyDeskMinSize({bool keepMaximizedSize = false}) async {
  try {
    if (Platform.isWindows &&
        !bind.isIncomingOnly() &&
        bind.mainGetLocalOption(key: 'md-hide-flutter') != 'N' &&
        (MdShell.available ?? await MdShell.probe())) {
      await _sizeWindowsNativeHome(keepMaximizedSize: keepMaximizedSize);
      return;
    }
    final size =
        await _usesMacSwiftUIHome() ? _macSwiftUIHomeSize : mdMainWindowSize;
    await windowManager.setMinimumSize(size);
    await windowManager.setMaximumSize(size);
    if (!keepMaximizedSize && await windowManager.getSize() != size) {
      await windowManager.setSize(size);
    }
    await windowManager.setMaximizable(false);
  } catch (error) {
    debugPrint('Unable to set MyDesk main window size: $error');
  }
}

Future<void> _sizeWindowsNativeHome({required bool keepMaximizedSize}) async {
  final scale = windowManager.getDevicePixelRatio();
  // The pinned window_manager hidden title bar keeps 8 physical pixels on
  // each side and at the bottom, plus 1 at the top on Windows 11.
  final frame = Size((1280 * scale).roundToDouble() + 16,
      (800 * scale).roundToDouble() + (isWin10 ? 8 : 9));
  final logical = frame / scale;
  // The plugin truncates tracking limits to whole DIPs.
  await windowManager.setMinimumSize(
      Size(logical.width.floorToDouble(), logical.height.floorToDouble()));
  await windowManager.setMaximumSize(
      Size(logical.width.ceilToDouble(), logical.height.ceilToDouble()));
  if (!keepMaximizedSize &&
      await windowManager.getSize(ignoreDevicePixelRatio: true) != frame) {
    await windowManager.setSize(frame, ignoreDevicePixelRatio: true);
  }
  await windowManager.setMaximizable(false);
}

Future<void> restoreMyDeskMainWindow({Duration? timeout}) async {
  var swiftUI = false;
  if (Platform.isMacOS) {
    final probe = _usesMacSwiftUIHome();
    swiftUI = await (timeout == null ? probe : probe.timeout(timeout));
  }
  // The Windows plugin posts SC_MAXIMIZE, so the request can still be pending.
  var restoreMaximized = false;
  final restore = restoreWindowPosition(WindowType.Main,
      macPrimaryScreenOrigin: swiftUI,
      onMainWindowMaximize: () => restoreMaximized = true);
  final restored = await (timeout == null ? restore : restore.timeout(timeout));
  final sizing = swiftUI
      ? _sizeRestoredMacHome(restored, restoreMaximized)
      : ensureMyDeskMinSize(
          keepMaximizedSize: Platform.isWindows && restoreMaximized);
  await (timeout == null ? sizing : sizing.timeout(timeout));
}

Future<void> _sizeRestoredMacHome(bool restored, bool maximized) async {
  try {
    final bounds = await windowManager.getBounds(ignoreDevicePixelRatio: true);
    final screens = await window_size.getScreenList();
    // window_size flips Y at the highest display. window_manager uses the primary display.
    final origin = screens.firstOrNull?.frame.top ?? 0.0;
    Rect? visible;
    var largestArea = 0.0;
    for (final screen in screens) {
      final workArea = screen.visibleFrame.translate(0, -origin);
      final overlap = bounds.intersect(workArea);
      if (overlap.isEmpty) continue;
      final area = overlap.width * overlap.height;
      if (area > largestArea) {
        largestArea = area;
        visible = workArea;
      }
    }
    final center = visible == null;
    visible ??= ((await window_size.getWindowInfo()).screen?.visibleFrame ??
            screens.firstOrNull?.visibleFrame)
        ?.translate(0, -origin);
    final size = visible == null
        ? _macSwiftUIHomeSize
        : Size(min(_macSwiftUIHomeSize.width, visible.width),
            min(_macSwiftUIHomeSize.height, visible.height));
    await windowManager.setMinimumSize(size);
    await windowManager.setMaximumSize(size);
    if (!maximized) {
      if (size != bounds.size) {
        await windowManager.setSize(size, ignoreDevicePixelRatio: true);
      }
      if (restored && visible != null) {
        final position = center
            ? visible.center - Offset(size.width / 2, size.height / 2)
            : Offset(
                bounds.left.clamp(visible.left, visible.right - size.width)
                    .toDouble(),
                bounds.top.clamp(visible.top, visible.bottom - size.height)
                    .toDouble(),
              );
        await windowManager.setPosition(position, ignoreDevicePixelRatio: true);
      }
    }
    await windowManager.setMaximizable(false);
  } catch (error) {
    debugPrint('Unable to restore MyDesk main window size and position: $error');
    await ensureMyDeskMinSize(keepMaximizedSize: maximized);
  }
}

enum MdNav { device, allDevices, assist, favorites, account, settings, portForward }

class MdNavState {
  final MdNav nav;
  final String? deviceId;
  const MdNavState(this.nav, [this.deviceId]);
}

class MyDeskHome extends StatefulWidget {
  const MyDeskHome({Key? key, this.useNativeShell = true}) : super(key: key);

  final bool useNativeShell;

  @override
  State<MyDeskHome> createState() => _MyDeskHomeState();
}

class _MyDeskHomeState extends State<MyDeskHome> with MdHomeShell<MyDeskHome> {
  final nav = Rx<MdNavState>(const MdNavState(MdNav.assist));
  final devices = MdDevices.instance;
  late final StreamSubscription<String> _accountSub;

  @override
  void initState() {
    super.initState();
    _accountSub = gFFI.userModel.userName.listen((username) {
      if (username.isEmpty && nav.value.nav == MdNav.account) {
        _go(const MdNavState(MdNav.assist));
      }
    });
    devices.start();
    MdIncomingState.instance.start();
    // Background check + auto-download; once the package is ready, ask
    // whether to update and restart (once per version).
    final upd = MdUpdateModel.instance;
    upd.addListener(_onUpdateState);
    upd.startAutoCheck();
    if (widget.useNativeShell) shellInit();
  }

  @override
  bool get shellOn => widget.useNativeShell && super.shellOn;

  @override
  MdNavState get shellNav => nav.value;

  @override
  void shellGo(MdNavState s) => _go(s);

  @override
  void shellOpenSettings() => _openSettings();

  String? _promptedVersion;

  void _onUpdateState() {
    final upd = MdUpdateModel.instance;
    if (upd.phase != MdUpdatePhase.ready || !mounted) return;
    if (upd.latestVersion == _promptedVersion) return;
    _promptedVersion = upd.latestVersion;
    unawaited(showMdUpdateDialog(context));
  }

  @override
  void dispose() {
    unawaited(_accountSub.cancel());
    MdUpdateModel.instance.removeListener(_onUpdateState);
    shellDispose();
    super.dispose();
  }

  void _go(MdNavState s) {
    nav.value = s;
    shellChanged();
  }

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return Theme(
      data: mdThemeData(),
      child: Container(
        // macOS native shell: transparent, so a native page can show
        // through; every Flutter page paints its own background.
        color: shellOn
            ? Colors.transparent
            : (MdWin.on ? MdWin.content : MdColors.contentBg),
        child: _shellInset(AnimatedBuilder(
          animation: Listenable.merge([incoming, MdAppLock.instance]),
          builder: (_, __) => _withCaptions(() {
            if (MdAppLock.instance.locked) {
              // macOS: the native lock page shows through (md_shell.swift).
              if (shellOn && MdLockNative.supported) {
                return const SizedBox.expand();
              }
              return _opaque(const MdLockView());
            }
            if (incoming.expanded && incoming.count > 0) {
              if (shellOn && shellIncomingNative) {
                return MdWin.on
                    ? const ColoredBox(color: MdWin.content)
                    : const SizedBox.expand();
              }
              return _opaque(const BeingControlledView());
            }
            // macOS: the native sidebar and top bar sit beside this view
            // (custom/macos/md_shell.swift); only the page body is Flutter.
            if (shellOn) {
              return AnimatedBuilder(
                animation: devices,
                builder: (_, __) => Obx(() {
                  shellChanged();
                  // A native page fills the content area; Flutter draws only dialogs.
                  // On Windows the Flutter HWND is opaque, so paint MdWin.content
                  // behind modal dialogs instead of transparent black.
                  if (shellNativePage(nav.value)) {
                    return MdWin.on
                        ? const ColoredBox(color: MdWin.content)
                        : const SizedBox.expand();
                  }
                  return ColoredBox(
                    color: MdWin.on ? MdWin.content : MdColors.contentBg,
                    child: _body(nav.value),
                  );
                }),
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  // UU: 240 wide, shrinking to 200 in narrow windows.
                  width: MediaQuery.sizeOf(context).width < 880
                      ? MdSizes.sidebarMinWidth
                      : MdSizes.sidebarWidth,
                  child: Container(
                    decoration: MdWin.on
                        ? const BoxDecoration(
                            color: MdWin.chrome,
                            border: Border(
                                right: BorderSide(color: MdWin.chromeLine)),
                          )
                        : const BoxDecoration(color: MdColors.sidebarBg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // macOS: room for the traffic lights. Windows: UU's
                        // 48 title-bar row with the logo and product name.
                        MdDragArea(
                          child: MdWin.on
                              ? const _WinBrand()
                              : const SizedBox(height: 44),
                        ),
                        const IncomingBanner(),
                        const MdServiceReloadNotice(),
                        Expanded(
                          child: AnimatedBuilder(
                            animation: devices,
                            builder: (_, __) => Obx(() =>
                                MdSidebar(state: nav.value, onNavigate: _go)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: AnimatedBuilder(
                    animation: devices,
                    builder: (_, __) => Obx(() => _content(nav.value)),
                  ),
                ),
              ],
            );
          }),
        )),
      ),
    );
  }

  /// macOS native shell: while a dialog makes this view cover the whole
  /// window, keep the page where the native sidebar and top bar leave it.
  Widget _shellInset(Widget child) => ValueListenableBuilder(
        valueListenable: MdShell.dialogInsets,
        builder: (context, v, _) {
          final media = MediaQuery.of(context);
          final size = media.size;
          final on = shellOn &&
              v != null &&
              (size.width - v.full.width).abs() < 1 &&
              (size.height - v.full.height).abs() < 1;
          final inset = on ? v.inset : EdgeInsets.zero;
          return Padding(
            padding: inset,
            child: MediaQuery(
              data: media.copyWith(
                  size: Size(size.width - inset.horizontal,
                      size.height - inset.vertical)),
              child: child,
            ),
          );
        },
      );

  Widget _opaque(Widget child) => shellOn
      ? ColoredBox(
          color: MdWin.on ? MdWin.content : MdColors.contentBg, child: child)
      : child;

  /// Windows / Linux: native caption buttons pinned to the top-right corner
  /// over every home state (devices, lock screen, being-controlled view).
  Widget _withCaptions(Widget Function() build) {
    final child = build();
    if (!MdWindowCaptions.shown ||
        (shellOn && (!shellFullWindow || shellIncomingNative))) {
      return child;
    }
    return Stack(fit: StackFit.expand, children: [
      child,
      const Positioned(top: 0, right: 0, child: MdWindowCaptions()),
    ]);
  }

  void _openSettings([MdSettingsTab tab = MdSettingsTab.general]) {
    if (Platform.isMacOS) {
      showMdSettings(context, tab: tab);
    } else if (MdNativeSettings.available) {
      MdNativeSettings.open(context, tab).then((ok) {
        if (!ok && mounted) _go(const MdNavState(MdNav.settings));
      });
    } else {
      _go(const MdNavState(MdNav.settings));
    }
  }

  Widget _content(MdNavState s) {
    final current = mdHomePage(s);
    final page = current.page;
    final peer = current.peer;
    final title = current.title;
    final body = _body(s);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MdDragArea(
          child: ColoredBox(
            color: MdWin.on ? MdWin.chrome : Colors.transparent,
            child: MdTopBar(
              // Windows: UU puts the device name in the page, under the bar.
              title: MdWin.on && page == MdNav.device ? '' : title,
              peer: MdWin.on ? null : peer,
              onAccount: () => _go(const MdNavState(MdNav.account)),
              onSettings: _openSettings,
              onPeerRemoved: () => _go(const MdNavState(MdNav.allDevices)),
            ),
          ),
        ),
        Divider(
            height: 1,
            thickness: 1,
            color: MdWin.on ? MdWin.chromeLine : MdColors.divider),
        Expanded(child: body),
      ],
    );
  }

  /// The page body for [s], without the top bar.
  Widget _body(MdNavState s) {
    final current = mdHomePage(s);
    final page = current.page;
    final peer = current.peer;
    final username = gFFI.userModel.userName.value;
    final Widget body;
    switch (page) {
      case MdNav.device:
        body = peer == null
            ? Center(child: Text(tr('设备不存在'), style: MdText.itemDim))
            : DevicePage(
                peer: peer,
                onRemoved: () => _go(const MdNavState(MdNav.allDevices)),
              );
        break;
      case MdNav.allDevices:
        body = AllDevicesPage(
          peers: devices.all,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.favorites:
        body = FavoritesPage(
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.assist:
      case MdNav.portForward:
        body = const MdServerSetupGate(child: AssistPage());
        break;
      case MdNav.settings:
        body = mdRemoteConfigGuard(const MdSettingsPage());
        break;
      case MdNav.account:
        body = mdRemoteConfigGuard(MdAccountPage(
          key: ValueKey(username),
          username: username,
          devices: devices.accountPeers,
        ));
        break;
    }
    return body;
  }
}

/// UU (Windows): 16 px logo 17 from the left, 12 px product name.
class _WinBrand extends StatelessWidget {
  const _WinBrand();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 48,
      child: Row(children: [
        const SizedBox(width: 17),
        Image.asset('assets/icon-windows.png', width: 16, height: 16),
        const SizedBox(width: 11),
        Text(mdAppName,
            style: mdWindowsUiWeight(const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: MdColors.textPrimary))),
      ]),
    );
  }
}
