import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../widgets/open_icon.dart';
import 'package:flutter_hbb/common.dart' show isMacOS, isWindows, loadIcon;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';

import 'connection_info.dart';
import 'control_center_menu.dart';
import 'floating_ball.dart';
import 'security_panel.dart';
import 'session_state.dart';
import '../i18n/i18n.dart';
import '../theme.dart';

Color myDeskSessionBarColor(BuildContext context) =>
    MdColors.adaptive(context, const Color(0xffe9ecf1), MdColors.darkRaised);
const _titleColor = Color(0xff28313d);

// UU 4.50's session bar is 40 high on Windows and macOS (measured; see
// kDesktopRemoteTabBarHeight), with 32-high tabs sitting flush on the canvas.
final double _font = isWindows ? 14 : 13;
const double _smallFont = 12;
const double _tabHeight = 32;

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
        style: TextStyle(
            fontSize: _font,
            color: MdColors.adaptive(context, _titleColor, MdColors.darkText)),
        child: Row(
          children: [
            if (!isMacOS)
              // UU: a 46-wide logo cell, the same width as a caption button.
              SizedBox(
                width: isWindows ? 46 : 36,
                child: Center(child: loadIcon(isWindows ? 20 : 16)),
              ),
            if (tabs.length > 1)
              Expanded(flex: 2, child: peerTabs)
            else ...[
              Flexible(
                flex: 2,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 160),
                  margin: const EdgeInsets.only(left: 8, right: 6),
                  child: Text(
                    myDeskDeviceName(page.id, ffi),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
              ),
              _SecurityShield(id: page.id, ffi: ffi),
              const SizedBox(width: 8),
            ],
            Expanded(
              flex: 3,
              child: Row(
                children: [
                  if (ffi != null)
                    Flexible(child: _MonitorTabs(key: ValueKey(ffi), ffi: ffi)),
                  GestureDetector(
                    onPanStart: (_) {},
                    child: AddButton(
                      glyphBuilder: isWindows
                          ? (size, color) =>
                              MdOpenIcon(Icons.add, size: size, color: color)
                          : null,
                    ),
                  ),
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
  const _SecurityShield({required this.id, required this.ffi});

  final String id;
  final FFI? ffi;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final security = MdSessionSecurity(id);
      final valid = security.valid;
      final color = !valid
          ? const Color(0xff818995)
          : security.trusted
              ? const Color(0xff327b59)
              : const Color(0xffb8681f);
      final ffi = this.ffi;
      final open = valid && ffi != null && !ffi.closed;
      return Tooltip(
        message:
            valid ? '${security.summary} / ${security.transport}' : tr('正在连接'),
        waitDuration: const Duration(milliseconds: 600),
        child: Builder(
          builder: (anchor) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            // Keep clicks from starting a window drag on the title bar.
            onPanStart: (_) {},
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                borderRadius: BorderRadius.circular(5),
                hoverColor: MdColors.adaptive(
                    context, Colors.black.withAlpha(13), MdColors.darkBorder),
                onTap: open ? () => showMdSecurityPanel(anchor, ffi) : null,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      MdOpenIcon(
                        security.trusted
                            ? Icons.verified_user_outlined
                            : Icons.gpp_maybe_outlined,
                        size: 16,
                        color: color,
                      ),
                      if (valid && security.lan) ...[
                        const SizedBox(width: 4),
                        Text(
                          tr('局域网'),
                          style: TextStyle(
                              fontSize: _smallFont,
                              height: 1.2,
                              color: MdColors.adaptive(
                                  context,
                                  const Color(0xff646a73),
                                  MdColors.darkSecondary)),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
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
    const radius = BorderRadius.vertical(top: Radius.circular(8));
    final tab = Padding(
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
            color: MdColors.isMacDark(context)
                ? (selected ? MdColors.darkControl : MdColors.darkRaised)
                : (selected ? Colors.white : const Color(0xffe0e4eb)),
            borderRadius: radius,
            child: InkWell(
              onTap: onTap,
              borderRadius: radius,
              child: SizedBox(
                height: _tabHeight,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      MdOpenIcon(Icons.monitor_outlined,
                          size: 18, color: _titleColor),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: _smallFont,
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
    // Tabs hang from the bottom edge so the selected one joins the canvas.
    return Align(alignment: Alignment.bottomCenter, child: tab);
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
    final controls = Obx(() {
      final state = controller.state.value;
      if (state.tabs.isEmpty ||
          (floating &&
              (!stateGlobal.fullscreen.value ||
                  stateGlobal.showTabBar.value ||
                  myDeskHideFloatingBall.value))) {
        return const SizedBox.shrink();
      }
      final tab = state.selectedTabInfo;
      final page = tab.page as RemotePage;
      final session = page.toolbarState as MyDeskSessionState;
      if (floating && stateGlobal.relativeMouseModeState[page.id] == true) {
        return const SizedBox.shrink();
      }
      if (!floating) {
        return MyDeskControlCenterButton(
          key: ValueKey(session),
          session: session,
          onExit: tab.onTabCloseButton,
        );
      }
      return MdFloatingBallHost(
        builder: (dock) => MyDeskControlCenterButton(
          key: ValueKey(session),
          session: session,
          onExit: tab.onTabCloseButton,
          floating: true,
          dock: dock,
        ),
      );
    });
    return floating ? MdFloatingBallShortcut(child: controls) : controls;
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
    final ffi = widget.ffi;

    // UU: the signal opens the 连接信息 panel.
    return MouseRegion(
      cursor: ffi == null ? MouseCursor.defer : SystemMouseCursors.click,
      child: Builder(
        builder: (anchor) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: ffi == null || ffi.closed
              ? null
              : () => showMdConnectionInfo(anchor, ffi, widget.session),
          child: _statusRow(network, time),
        ),
      ),
    );
  }

  Widget _statusRow(QualityMonitorModel? network, String time) {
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
            style: TextStyle(
              color: _titleColor,
              fontSize: _smallFont,
              fontFeatures: const [FontFeature.tabularFigures()],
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
      // UU color-connect-state-low / -mid / -high.
      1 => const Color(0xffed293a),
      2 => const Color(0xffe57c00),
      _ => const Color(0xff00b675),
    };
    return Tooltip(
      message: bars == 0 ? tr('等待延迟数据') : tr('延迟 {0} ms', [delay]),
      child: Semantics(
        label: tr('连接信号 {0}/4', [bars]),
        child: SizedBox(
          height: isWindows ? 15 : 13,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < 4; i++)
                SizedBox(
                  width: isWindows ? 4.5 : 4,
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 1),
                      width: isWindows ? 1.8 : 2.5,
                      height: isWindows ? 4 + i * 3 : 4 + i * 2.5,
                      decoration: BoxDecoration(
                        color: i < bars ? color : const Color(0xffa7afbb),
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
