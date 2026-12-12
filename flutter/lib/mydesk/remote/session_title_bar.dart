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
import 'session_tab_surface.dart';
import '../i18n/i18n.dart';
import '../theme.dart';

Color myDeskSessionBarColor(BuildContext context) =>
    MdColors.adaptive(context, const Color(0xffe9ecf1), MdColors.darkRaised);
const _titleColor = Color(0xff28313d);

// The selected surface joins the canvas, but all interactive content is
// centered on the full title bar height.
final double _font = isWindows ? 14 : 13;
const double _smallFont = 12;
const double _addGlyphSize = 12;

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
              Flexible(flex: 2, child: peerTabs)
            else ...[
              Flexible(
                flex: 2,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 160),
                  margin: const EdgeInsets.only(left: 8, right: 6),
                  child: Text(
                    myDeskDeviceName(page.id, ffi, showId: false),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w500,
                      height: 1.2,
                      leadingDistribution: TextLeadingDistribution.even,
                    ),
                  ),
                ),
              ),
              _SecurityShield(id: page.id, ffi: ffi),
              const SizedBox(width: 8),
            ],
            Flexible(
              flex: 3,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (ffi != null)
                    Flexible(child: _MonitorTabs(key: ValueKey(ffi), ffi: ffi)),
                  // UU: a hairline between the display tabs and 「+」.
                  Container(
                    width: 1,
                    height: 14,
                    margin: const EdgeInsets.only(left: 6, right: 4),
                    color: MdColors.isMacDark(context)
                        ? Colors.white.mdAlpha(0.2)
                        : const Color(0xFF8A8C8E),
                  ),
                  GestureDetector(
                    onPanStart: (_) {},
                    child: AddButton(
                      boxSize: 32,
                      glyphBuilder: (_, color) => Center(
                        child: SizedBox.square(
                          dimension: _addGlyphSize,
                          child: MdOpenIcon(Icons.add, color: color),
                        ),
                      ),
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
      alignment: Alignment.centerLeft,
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
              crossAxisAlignment: CrossAxisAlignment.center,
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

  // UU Mac (measured on its 40 pt bar): the selected display is the white
  // flared tab; the others are unfilled (label #5A5D60) and show a #C3C8CD
  // 28 pt pill, 6 pt from top and bottom, only under the pointer. Icon and label sit on the bar's centre line.
  Widget _monitor(String label, {required bool selected, VoidCallback? onTap}) {
    final dark = MdColors.isMacDark(context);
    final foreground = dark
        ? MdColors.darkText
        : (selected ? _titleColor : const Color(0xFF5A5D60));
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        MdOpenIcon(Icons.monitor_outlined, size: 14, color: foreground),
        const SizedBox(width: 6),
        Text(
          label,
          // CJK fonts carry a tall ascent; even leading keeps the glyphs
          // centred on the icon instead of sitting below it.
          style: TextStyle(
            fontSize: _smallFont,
            height: 1.2,
            leadingDistribution: TextLeadingDistribution.even,
            color: foreground,
          ),
        ),
      ],
    );
    if (!selected) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: GestureDetector(
          onPanStart: (_) {},
          child: Semantics(
            selected: false,
            button: true,
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: onTap,
                borderRadius: BorderRadius.circular(6),
                hoverColor: dark ? const Color(0xFF46474B) : const Color(0xFFC3C8CD),
                splashColor: Colors.transparent,
                highlightColor: Colors.black.mdAlpha(0.06),
                child: SizedBox(
                  height: kDesktopRemoteTabBarHeight - 12,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    child: Center(widthFactor: 1, child: content),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    final background = dark ? MdColors.darkControl : Colors.white;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onTap == null ? () {} : null,
      onPanStart: (_) {},
      child: Semantics(
        selected: selected,
        button: true,
        child: MdSessionTabSurface(
          color: background,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                height: kDesktopRemoteTabBarHeight,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Center(widthFactor: 1, child: content),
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
    this.hiddenByNativeDock = false,
  });

  final DesktopTabController controller;
  final bool floating;
  final bool hiddenByNativeDock;

  @override
  Widget build(BuildContext context) {
    final controls = Obx(() {
      final state = controller.state.value;
      if (hiddenByNativeDock ||
          state.tabs.isEmpty ||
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
