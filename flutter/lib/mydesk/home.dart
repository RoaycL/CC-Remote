// MyDesk desktop home: sidebar navigation + top bar + content pages.
// Hosted inside upstream DesktopHomePage (which keeps its lifecycle logic:
// permission checks, service start, deep links), see custom/apply.py hook.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show gFFI, isLinux, isWindows;
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import 'devices.dart';
import 'theme.dart';
import 'pages/account_page.dart';
import 'pages/all_devices_page.dart';
import 'pages/assist_page.dart';
import 'pages/device_page.dart';
import 'pages/server_settings_page.dart';
import 'widgets/incoming_banner.dart';
import 'widgets/sidebar.dart';
import 'widgets/top_bar.dart';
import 'widgets/window_chrome.dart';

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

enum MdNav { device, allDevices, assist, favorites, account }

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
  }

  @override
  void dispose() {
    unawaited(_accountSub.cancel());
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
          animation: incoming,
          builder: (_, __) {
            if (incoming.expanded && incoming.count > 0) {
              return BeingControlledView(
                titleBar: mdUseWindowChrome
                    ? const ColoredBox(
                        color: MdColors.sidebarBg,
                        child: Row(
                          children: [
                            SizedBox(
                              width: MdSizes.sidebarWidth,
                              child: MdWindowBrand(),
                            ),
                            Expanded(
                              child: MdWindowDragArea(
                                child: SizedBox(height: MdSizes.topBarHeight),
                              ),
                            ),
                            SizedBox(
                              height: MdSizes.topBarHeight,
                              child: MdWindowActions(),
                            ),
                          ],
                        ),
                      )
                    : null,
              );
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
                        if (mdUseWindowChrome)
                          const MdWindowBrand()
                        else
                          const DragToMoveArea(child: SizedBox(height: 44)),
                        const IncomingBanner(),
                        Expanded(
                          child: AnimatedBuilder(
                            animation: devices,
                            builder: (_, __) => Obx(() => MdSidebar(
                                state: nav.value, onNavigate: _go)),
                          ),
                        ),
                        if ((isWindows || isLinux) && !bind.isDisableSettings())
                          const _SidebarSettings(),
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
        title = '全部设备';
        break;
      case MdNav.assist:
        title = '远程协助';
        break;
      case MdNav.favorites:
        title = '收藏设备';
        break;
      case MdNav.account:
        title = '我的';
        break;
    }
    final needsLogin = page == MdNav.allDevices &&
        gFFI.userModel.userName.value.trim().isEmpty &&
        !bind.isDisableAccount();
    final Widget body;
    switch (page) {
      case MdNav.device:
        body = peer == null
            ? const Center(child: Text('设备不存在', style: MdText.itemDim))
            : DevicePage(peer: peer);
        break;
      case MdNav.allDevices:
        body = AllDevicesPage(
          peers: needsLogin ? const [] : devices.all,
          needsLogin: needsLogin,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.favorites:
        body = AllDevicesPage(
          peers: devices.favorites,
          emptyHint: '还没有收藏的设备',
          grouped: false,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.assist:
        body = const MdServerSetupGate(child: AssistPage());
        break;
      case MdNav.account:
        body = MdAccountPage(
          key: ValueKey(username),
          username: username,
          devices: devices.accountPeers,
        );
        break;
    }
    void openAllDevices() => _go(const MdNavState(MdNav.allDevices));
    final topBar = MdTopBar(
      title: needsLogin ? '' : title,
      peer: peer,
      onAccount: () => _go(const MdNavState(MdNav.account)),
      onDevices: openAllDevices,
      onPeerRemoved: openAllDevices,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (mdUseWindowChrome) topBar else DragToMoveArea(child: topBar),
        const Divider(height: 1, thickness: 1, color: MdColors.divider),
        Expanded(child: body),
      ],
    );
  }
}

class _SidebarSettings extends StatelessWidget {
  const _SidebarSettings();

  @override
  Widget build(BuildContext context) => Material(
        color: MdColors.sidebarBg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Divider(height: 1, thickness: 1, color: MdColors.cardBorder),
            ListTile(
              dense: true,
              minLeadingWidth: 18,
              horizontalTitleGap: 10,
              leading: const Icon(Icons.settings_outlined, size: 18),
              title: const Text('设置', style: MdText.section),
              onTap: DesktopTabPage.onAddSetting,
            ),
          ],
        ),
      );
}
