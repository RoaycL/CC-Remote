import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isMacOS, loadIcon;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';

import 'control_center_menu.dart';
import 'session_state.dart';
import '../i18n/i18n.dart';

const myDeskSessionBarColor = Color(0xffe9ecf1);
const _titleColor = Color(0xff28313d);

class MyDeskSessionTitleBar extends StatelessWidget {
  const MyDeskSessionTitleBar({
    super.key,
    required this.controller,
    required this.peerTabs,
  });

  final DesktopTabController controller;
  final Widget peerTabs;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final tabs = controller.state.value.tabs;
      if (tabs.isEmpty) return const SizedBox.shrink();
      final page = controller.state.value.selectedTabInfo.page as RemotePage;
      final session = page.toolbarState as MyDeskSessionState;
      final ffi = session.connected.value;

      return DefaultTextStyle(
        style: const TextStyle(fontSize: 12, color: _titleColor),
        child: Row(
          children: [
            if (!isMacOS)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: loadIcon(16),
              ),
            if (tabs.length > 1)
              Expanded(flex: 2, child: peerTabs)
            else ...[
              Flexible(
                flex: 2,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 124),
                  margin: const EdgeInsets.only(left: 8, right: 6),
                  child: Text(
                    myDeskDeviceName(page.id, ffi),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              _SecurityShield(id: page.id),
              const SizedBox(width: 8),
            ],
            Expanded(
              flex: 3,
              child: Row(
                children: [
                  if (ffi != null)
                    Flexible(child: _MonitorTabs(key: ValueKey(ffi), ffi: ffi)),
                  GestureDetector(onPanStart: (_) {}, child: const AddButton()),
                  _SessionStatus(session: session, ffi: ffi),
                ],
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _SecurityShield extends StatelessWidget {
  const _SecurityShield({required this.id});

  final String id;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final connection = ConnectionTypeState.find(id);
      final valid = connection.isValid();
      final encrypted = connection.secure.value == ConnectionType.strSecure;
      final direct = connection.direct.value == ConnectionType.strDirect;
      final fingerprint = FingerprintState.find(id).value;
      final streamType = connection.stream_type.value;
      final lan = streamType == 'LAN' || streamType == 'LAN (unverified)';
      final lanUnverified = streamType == 'LAN (unverified)';
      final security = lanUnverified
          ? tr('对方身份未经核实')
          : encrypted
              ? tr('加密连接')
              : tr('未加密连接');
      final transport = lan
          ? tr('局域网直连')
          : direct
              ? tr('直连')
              : tr('中继');
      final trusted = encrypted && !lanUnverified;
      return Tooltip(
        message: [
          if (valid) '$security / $transport' else tr('正在连接'),
          if (valid && fingerprint.isNotEmpty) tr('指纹 {0}', [fingerprint]),
        ].join('\n'),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              trusted ? Icons.verified_user_outlined : Icons.shield_outlined,
              size: 15,
              color: !valid
                  ? const Color(0xff818995)
                  : trusted
                      ? const Color(0xff327b59)
                      : const Color(0xffa46832),
            ),
            if (valid && lan) ...[
              const SizedBox(width: 4),
              Text(
                tr('局域网'),
                style: const TextStyle(
                    fontSize: 11, height: 1.2, color: Color(0xff646a73)),
              ),
            ],
          ],
        ),
      );
    });
  }
}

class _MonitorTabs extends StatefulWidget {
  const _MonitorTabs({super.key, required this.ffi});

  final FFI ffi;

  @override
  State<_MonitorTabs> createState() => _MonitorTabsState();
}

class _MonitorTabsState extends State<_MonitorTabs> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.bottomLeft,
      widthFactor: 1,
      child: Listener(
        onPointerSignal: (event) {
          if (event is! PointerScrollEvent ||
              event.scrollDelta.dx != 0 ||
              !_scroll.hasClients ||
              _scroll.position.maxScrollExtent == 0) {
            return;
          }
          GestureBinding.instance.pointerSignalResolver.register(event, (_) {
            _scroll.position.pointerScroll(event.scrollDelta.dy);
          });
        },
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: Obx(() {
            final ffi = widget.ffi;
            final displays = ffi.ffiModel.pi.displays;
            final active = CurrentDisplayState.find(ffi.id).value;
            final canSwitch = myDeskCanSwitchDisplay(ffi);
            return Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (active == kAllDisplayValue && displays.isNotEmpty)
                  _monitor(tr('全部显示屏'), selected: true),
                for (var i = 0; i < displays.length; i++)
                  _monitor(
                    myDeskDisplayLabel(i, displays[i]),
                    selected: i == active,
                    onTap: canSwitch && i != active
                        ? () => myDeskSwitchDisplay(ffi, i)
                        : null,
                  ),
              ],
            );
          }),
        ),
      ),
    );
  }

  Widget _monitor(String label, {required bool selected, VoidCallback? onTap}) {
    const radius = BorderRadius.vertical(top: Radius.circular(7));
    return Padding(
      padding: const EdgeInsets.only(right: 3),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: onTap == null ? () {} : null,
        onPanStart: (_) {},
        child: Semantics(
          selected: selected,
          button: true,
          child: Material(
            color: selected ? Colors.white : const Color(0xffe0e4eb),
            borderRadius: radius,
            child: InkWell(
              onTap: onTap,
              borderRadius: radius,
              child: SizedBox(
                height: 24,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      const Icon(Icons.monitor_outlined,
                          size: 13, color: _titleColor),
                      const SizedBox(width: 5),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 11,
                          color: _titleColor,
                          fontWeight:
                              selected ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MyDeskSessionControls extends StatelessWidget {
  const MyDeskSessionControls({
    super.key,
    required this.controller,
    this.floating = false,
  });

  final DesktopTabController controller;
  final bool floating;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final state = controller.state.value;
      if (state.tabs.isEmpty ||
          (floating &&
              (!stateGlobal.fullscreen.value ||
                  stateGlobal.showTabBar.value))) {
        return const SizedBox.shrink();
      }
      final tab = state.selectedTabInfo;
      final page = tab.page as RemotePage;
      final session = page.toolbarState as MyDeskSessionState;
      if (floating && stateGlobal.relativeMouseModeState[page.id] == true) {
        return const SizedBox.shrink();
      }
      return MyDeskControlCenterButton(
        key: ValueKey(session),
        session: session,
        onExit: tab.onTabCloseButton,
        floating: floating,
      );
    });
  }
}

class _SessionStatus extends StatefulWidget {
  const _SessionStatus({required this.session, required this.ffi});

  final MyDeskSessionState session;
  final FFI? ffi;

  @override
  State<_SessionStatus> createState() => _SessionStatusState();
}

class _SessionStatusState extends State<_SessionStatus> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _startTick();
  }

  @override
  void didUpdateWidget(covariant _SessionStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) _startTick();
  }

  void _startTick() {
    _tick?.cancel();
    if (widget.ffi != null) {
      _tick =
          Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final elapsed = widget.session.elapsed.elapsed;
    String digits(int value) => value.toString().padLeft(2, '0');
    final time = '${digits(elapsed.inHours)}:'
        '${digits(elapsed.inMinutes % 60)}:${digits(elapsed.inSeconds % 60)}';
    final network = widget.ffi?.qualityMonitorModel;

    return Padding(
      padding: const EdgeInsets.only(left: 4, right: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (network == null)
            const _SignalBars(delay: null)
          else
            ListenableBuilder(
              listenable: network,
              builder: (_, __) => _SignalBars(
                delay: int.tryParse(network.data.delay ?? ''),
              ),
            ),
          const SizedBox(width: 6),
          Text(
            time,
            style: const TextStyle(
              color: _titleColor,
              fontSize: 11,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _SignalBars extends StatelessWidget {
  const _SignalBars({required this.delay});

  final int? delay;

  @override
  Widget build(BuildContext context) {
    final bars = switch (delay) {
      null || < 0 => 0,
      <= 50 => 4,
      <= 120 => 3,
      <= 250 => 2,
      _ => 1,
    };
    final color = switch (bars) {
      1 => const Color(0xffbc4850),
      2 => const Color(0xffa87723),
      _ => const Color(0xff388462),
    };
    return Tooltip(
      message: bars == 0 ? tr('等待延迟数据') : tr('延迟 {0} ms', [delay]),
      child: Semantics(
        label: tr('连接信号 {0}/4', [bars]),
        child: SizedBox(
          height: 13,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < 4; i++)
                Container(
                  margin: const EdgeInsets.only(right: 1.5, bottom: 1),
                  width: 2.5,
                  height: 4 + i * 2.5,
                  decoration: BoxDecoration(
                    color: i < bars ? color : const Color(0xffa7afbb),
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
