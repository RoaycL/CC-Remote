// MyDesk desktop home: sidebar navigation + top bar + content pages.
// Hosted inside upstream DesktopHomePage (which keeps its lifecycle logic:
// permission checks, service start, deep links), see custom/apply.py hook.
import 'security/app_lock.dart';
import 'widgets/lock_view.dart';
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show gFFI;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import 'devices.dart';
import 'theme.dart';
import 'pages/account_page.dart';
import 'pages/all_devices_page.dart';
import 'pages/assist_page.dart';
import 'pages/device_page.dart';
import 'pages/server_settings_page.dart';
import 'settings/settings_page.dart';
import 'widgets/incoming_banner.dart';
import 'widgets/sidebar.dart';
import 'widgets/top_bar.dart';
import 'update.dart';
import 'updater/update_model.dart';
import 'i18n/i18n.dart';

Future<void> ensureMyDeskMinSize() async {
  const minSize = Size(900, 640);
  try {
    await windowManager.setMinimumSize(minSize);
    final size = await windowManager.getSize();
    if (size.width < minSize.width || size.height < minSize.height) {
      await windowManager.setSize(Size(
          size.width < minSize.width ? minSize.width : size.width,
          size.height < minSize.height ? minSize.height : size.height));
    }
  } catch (error) {
    debugPrint('Unable to set MyDesk main window size: $error');
  }
}

enum MdNav { device, allDevices, assist, favorites, account, settings }

class MdNavState {
  final MdNav nav;
  final String? deviceId;
  const MdNavState(this.nav, [this.deviceId]);
}

class MyDeskHome extends StatefulWidget {
  const MyDeskHome({Key? key}) : super(key: key);

  @override
  State<MyDeskHome> createState() => _MyDeskHomeState();
}

class _MyDeskHomeState extends State<MyDeskHome> {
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
  }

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
    super.dispose();
  }

  void _go(MdNavState s) => nav.value = s;

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return Theme(
      data: Theme.of(context).copyWith(
        scaffoldBackgroundColor: MdColors.contentBg,
        dividerColor: MdColors.divider,
      ),
      child: Container(
        color: MdColors.contentBg,
        child: AnimatedBuilder(
          animation: Listenable.merge([incoming, MdAppLock.instance]),
          builder: (_, __) {
            if (MdAppLock.instance.locked) return const MdLockView();
            if (incoming.expanded && incoming.count > 0) {
              return const BeingControlledView();
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: MdSizes.sidebarWidth,
                  child: Container(
                    color: MdColors.sidebarBg,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Room for the macOS traffic lights; aligns banner top
                        // with the top bar divider.
                        const DragToMoveArea(child: SizedBox(height: 44)),
                        const IncomingBanner(),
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
          },
        ),
      ),
    );
  }

  void _openSettings([MdSettingsTab tab = MdSettingsTab.general]) {
    if (Platform.isMacOS) {
      showMdSettings(context, tab: tab);
    } else {
      _go(const MdNavState(MdNav.settings));
    }
  }

  Widget _content(MdNavState s) {
    final username =
        s.nav == MdNav.account ? gFFI.userModel.userName.value : '';
    final page =
        s.nav == MdNav.account && username.isEmpty ? MdNav.assist : s.nav;
    Peer? peer;
    String title;
    switch (page) {
      case MdNav.device:
        peer = s.deviceId == null ? null : devices.byId(s.deviceId!);
        title = peer == null ? '' : mdDisplayName(peer);
        break;
      case MdNav.allDevices:
        title = tr('全部设备');
        break;
      case MdNav.assist:
        title = tr('远程协助');
        break;
      case MdNav.favorites:
        title = tr('收藏设备');
        break;
      case MdNav.account:
        title = tr('我的');
        break;
      case MdNav.settings:
        title = '';
        break;
    }
    final Widget body;
    switch (page) {
      case MdNav.device:
        body = peer == null
            ? Center(child: Text(tr('设备不存在'), style: MdText.itemDim))
            : DevicePage(peer: peer);
        break;
      case MdNav.allDevices:
        body = AllDevicesPage(
          peers: devices.all,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.favorites:
        body = AllDevicesPage(
          peers: devices.favorites,
          emptyHint: tr('还没有收藏的设备'),
          grouped: false,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.assist:
        body = const MdServerSetupGate(child: AssistPage());
        break;
      case MdNav.settings:
        body = const MdSettingsPage();
        break;
      case MdNav.account:
        body = MdAccountPage(
          key: ValueKey(username),
          username: username,
          devices: devices.accountPeers,
        );
        break;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DragToMoveArea(
          child: MdTopBar(
            title: title,
            peer: peer,
            onAccount: () => _go(const MdNavState(MdNav.account)),
            onSettings: _openSettings,
            onPeerRemoved: () => _go(const MdNavState(MdNav.allDevices)),
          ),
        ),
        const Divider(height: 1, thickness: 1, color: MdColors.divider),
        Expanded(child: body),
      ],
    );
  }
}
