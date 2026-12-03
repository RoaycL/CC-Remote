// MyDesk desktop home: sidebar navigation + top bar + content pages.
// Hosted inside upstream DesktopHomePage (which keeps its lifecycle logic:
// permission checks, service start, deep links), see custom/apply.py hook.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import 'devices.dart';
import 'theme.dart';
import 'pages/all_devices_page.dart';
import 'pages/assist_page.dart';
import 'pages/device_page.dart';
import 'pages/server_settings_page.dart';
import 'widgets/incoming_banner.dart';
import 'widgets/sidebar.dart';
import 'widgets/top_bar.dart';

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

enum MdNav { device, allDevices, assist, favorites }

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

  @override
  void initState() {
    super.initState();
    devices.start();
    MdIncomingState.instance.start();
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
                            builder: (_, __) => Obx(() => MdSidebar(
                                state: nav.value, onNavigate: _go)),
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

  Widget _content(MdNavState s) {
    Peer? peer;
    String title;
    switch (s.nav) {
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
    }
    final Widget body;
    switch (s.nav) {
      case MdNav.device:
        body = peer == null
            ? const Center(child: Text('设备不存在', style: MdText.itemDim))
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
          emptyHint: '还没有收藏的设备',
          grouped: false,
          onOpen: (p) => _go(MdNavState(MdNav.device, p.id)),
        );
        break;
      case MdNav.assist:
        body = const MdServerSetupGate(child: AssistPage());
        break;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DragToMoveArea(
          child: MdTopBar(
            title: title,
            peer: peer,
            onPeerRemoved: () => _go(const MdNavState(MdNav.allDevices)),
          ),
        ),
        const Divider(height: 1, thickness: 1, color: MdColors.divider),
        Expanded(child: body),
      ],
    );
  }
}
