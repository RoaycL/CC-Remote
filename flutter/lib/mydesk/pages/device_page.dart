// Device detail: preview card (进入桌面 / 远程开机) with the pinned tool strip.
import 'dart:ui' as ui;

import '../wallpaper/preview_effect.dart';
import '../wake/wake_model.dart';
import 'package:flutter/material.dart';

import '../widgets/open_icon.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../devices/device_actions.dart';
import '../theme.dart';
import '../widgets/device_sheets.dart';
import '../i18n/i18n.dart';
import '../widgets/incoming_banner.dart' show MdIncomingState;
import '../widgets/remote_sessions_panel.dart';
import '../devices/device_groups.dart' show isThisDevice;
import '../wallpaper/wallpaper_service.dart';
import '../widgets/top_bar.dart' show MdPeerHeader;
import '../remote_sessions/remote_sessions.dart';

class DevicePage extends StatelessWidget {
  final Peer peer;
  final VoidCallback? onRemoved;
  const DevicePage({Key? key, required this.peer, this.onRemoved})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      // UU (Windows): name row 25 below the title bar, 26 above the cards.
      padding: EdgeInsets.fromLTRB(
          MdSizes.pagePadding, MdWin.on ? 23 : 30, MdSizes.pagePadding, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (MdWin.on) ...[
                MdPeerHeader(peer: peer, onRemoved: onRemoved),
                const SizedBox(height: 24),
              ],
              MdRemoteSessionsPanel(
                  deviceId: peer.id, isSelf: isThisDevice(peer)),
              _PreviewCard(peer: peer),
            ],
          ),
        ),
      ),
    );
  }
}

class _PreviewCard extends StatelessWidget {
  final Peer peer;
  const _PreviewCard({required this.peer});

  @override
  Widget build(BuildContext context) {
    final actions = MdDeviceActions.instance;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: MdWin.on
          // UU (Windows): flat card, 1 px #E4E4E4.
          ? BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: MdWin.cardBorder),
            )
          : mdCard(
              color: Colors.white,
              boxShadow: const [
                BoxShadow(
                    color: Color(0x0A000000),
                    blurRadius: 10,
                    offset: Offset(0, 2)),
              ],
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(aspectRatio: 2.5, child: _Hero(peer: peer)),
          const Divider(height: 1, thickness: 1, color: MdColors.cardBorder),
          // UU: 600×284 card = 240 preview + 1 + 43 tool row (macOS);
          // Windows: a 50 tool row shading from #F5F4F4 to white.
          Container(
            height: MdWin.on ? 50 : 43,
            decoration: MdWin.on
                ? const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xFFF5F4F4), Colors.white],
                    ),
                  )
                : null,
            child: AnimatedBuilder(
              animation: mdToolStateListenable,
              builder: (context, _) {
                final tools = actions.pinned
                    .where((t) => mdToolVisible(peer, t))
                    .toList();
                return Row(children: [
                  for (var i = 0; i < tools.length; i++) ...[
                    if (i > 0) const _Sep(),
                    _Action(
                      icon: mdToolIcon(tools[i]),
                      label: mdToolLabel(tools[i]),
                      enabled: mdToolEnabled(peer, tools[i]),
                      onTap: () => mdRunTool(context, peer, tools[i]),
                    ),
                  ],
                  if (tools.isEmpty) const Spacer(),
                  const _Sep(),
                  _GridButton(onTap: () => showMdMoreTools(context, peer)),
                ]);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Top area of the preview card. We have no remote screenshot, so show a
/// soft gradient with the platform glyph. Online: click anywhere to connect.
/// Offline: dimmed, with a round power button when the device can be woken.
class _Hero extends StatefulWidget {
  final Peer peer;
  const _Hero({required this.peer});

  @override
  State<_Hero> createState() => _HeroState();
}

class _HeroState extends State<_Hero> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    return AnimatedBuilder(
      animation: Listenable.merge([
        MdWake.instance,
        MdIncomingState.instance,
        MdRemoteSessions.instance,
      ]),
      builder: (context, _) => _build(context, p, mdPeerOnline(p)),
    );
  }

  Widget _build(BuildContext context, Peer p, bool deviceOnline) {
    // 本机只展示信息，不能远程控制自己
    final isSelf = p.id == MdDevices.instance.selfId;
    final online = deviceOnline && !isSelf;
    // UU: when this computer already controls the device, the preview is
    // blurred with 「已建立远程连接」 and a button back to the session window.
    final selfId = MdDevices.instance.selfId;
    final connected = online &&
        selfId.isNotEmpty &&
        MdRemoteSessions.instance.sessionsOf(p.id).any((s) =>
            s.controllerId == selfId &&
            (s.type == 'remote' || s.type == 'view'));
    final hover = online && _hover && !connected;
    final previewActive = hover || connected;
    final canWake = !isSelf && mdCanWake(p);
    final wakeState = MdWake.instance.stateOf(p.id);
    final waking = wakeState == MdWakeState.sending ||
        wakeState == MdWakeState.sent ||
        wakeState == MdWakeState.waitingOnline;
    final wakeCaption = switch (wakeState) {
      MdWakeState.sending => tr('正在发送开机指令…'),
      MdWakeState.sent || MdWakeState.waitingOnline => tr('已发送开机指令，等待设备上线…'),
      MdWakeState.failed => mdWakeFailureText(MdWake.instance.failureOf(p.id)),
      _ => tr('远程开机'),
    };
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: online && !connected
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: online && !connected ? () => mdConnect(context, p.id) : null,
        child: AnimatedBuilder(
          animation: MdWallpapers.instance,
          builder: (context, _) {
            // 有壁纸就用设备自己的壁纸（和 UU 一样），没有就用系统配色占位
            final wallpaper = MdWallpapers.instance.imageFor(p.id);
            return ClipRect(
              child: Stack(fit: StackFit.expand, children: [
                if (wallpaper == null)
                  DecoratedBox(
                    decoration: BoxDecoration(gradient: _heroGradient(p)),
                  )
                else
                  TweenAnimationBuilder<double>(
                    tween: Tween(begin: 0.0, end: previewActive ? 1.0 : 0.0),
                    duration: const Duration(milliseconds: 150),
                    curve: Curves.easeOut,
                    child: Image(image: wallpaper, fit: BoxFit.cover),
                    builder: (context, amount, child) => Transform.scale(
                      scale: 1 + (mdPreviewScale - 1) * amount,
                      child: ImageFiltered(
                        enabled: amount > 0,
                        imageFilter: ui.ImageFilter.blur(
                          sigmaX: mdPreviewSourceSigma * amount,
                          sigmaY: mdPreviewSourceSigma * amount,
                          tileMode: ui.TileMode.clamp,
                        ),
                        child: child,
                      ),
                    ),
                  ),
                // 离线 / 本机：UU 只在壁纸上蒙一层很淡的白
                if (!online)
                  Positioned.fill(
                      child: ColoredBox(color: Colors.white.mdAlpha(0.22))),
                if (!canWake && wallpaper == null)
                  Center(
                    child: MdOpenIcon(
                      mdPlatformIcon(p),
                      size: 64,
                      color: Colors.white.mdAlpha(0.45),
                    ),
                  ),
                if (online)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 30,
                    // 和 UU 一样：平时只显示画面，悬停才在下方出现「进入桌面」
                    child: Center(child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 150),
                      opacity: hover ? 1 : 0,
                      child: AnimatedSlide(
                        duration: const Duration(milliseconds: 150),
                        offset: Offset(hover ? 0.03 : 0, 0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(tr('进入桌面'),
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  shadows: [
                                    Shadow(
                                        color: Color(0x33000000), blurRadius: 6)
                                  ],
                                )),
                            SizedBox(width: 8),
                            MdOpenIcon(Icons.arrow_forward_rounded,
                                size: 20, color: Colors.white),
                          ],
                        ),
                      ),
                    )),
                  ),
                if (connected)
                  Center(
                    child: _ConnectedOverlay(
                        onShow: () => mdConnect(context, p.id)),
                  ),
                if (canWake)
                  Center(
                    child: _PowerButton(
                      busy: waking,
                      onTap: () => mdWakePeer(context, p),
                    ),
                  ),
                if (canWake)
                  Align(
                    alignment: const Alignment(0, 0.78),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 32),
                      child: Text(
                        wakeCaption,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: wakeState == MdWakeState.failed
                              ? const Color(0xFFB4232A)
                              : MdColors.textSecondary,
                        ),
                      ),
                    ),
                  ),
                if (isSelf)
                  Align(
                    alignment: Alignment(0, 0.62),
                    child: Text(tr('这是本机，不能远程控制自己'),
                        style:
                            TextStyle(fontSize: 12, color: MdColors.textMuted)),
                  ),
              ]),
            );
          },
        ),
      ),
    );
  }
}

/// UU 4.50: 80-pt glyph, 12 gap, caption, 24 gap, 120×30 button.
class _ConnectedOverlay extends StatelessWidget {
  final VoidCallback onShow;
  const _ConnectedOverlay({required this.onShow});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // UU desktop_connected.svg (80×80): outlined screen, signal arcs.
        SizedBox(
          width: 80,
          height: 80,
          child: Stack(alignment: Alignment.topCenter, children: [
            Positioned(
              top: 6,
              child: MdOpenIcon(Icons.wifi_rounded,
                  size: 32, color: Colors.white.mdAlpha(0.82)),
            ),
            Positioned(
              top: 34,
              child: Container(
                width: 68,
                height: 40,
                decoration: BoxDecoration(
                  border:
                      Border.all(color: Colors.white.mdAlpha(0.82), width: 3),
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 10),
        Text(
          tr('已建立远程连接'),
          style: TextStyle(fontSize: 13, color: Colors.white.mdAlpha(0.78)),
        ),
        const SizedBox(height: 22),
        _ShowWindowButton(onTap: onShow),
      ],
    );
  }
}

class _ShowWindowButton extends StatefulWidget {
  final VoidCallback onTap;
  const _ShowWindowButton({required this.onTap});

  @override
  State<_ShowWindowButton> createState() => _ShowWindowButtonState();
}

class _ShowWindowButtonState extends State<_ShowWindowButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final color = _down
        ? MdColors.accentPressed
        : (_hover ? MdColors.accentHover : MdColors.accent);
    // IntrinsicWidth: inside the centred Column the aligned container would
    // otherwise stretch to the full card width.
    return IntrinsicWidth(
        child: MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _down = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          constraints: const BoxConstraints(minWidth: 124),
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            tr('显示远控窗口'),
            style: const TextStyle(fontSize: 14, color: Colors.white),
          ),
        ),
      ),
    ));
  }
}

/// 没有对方桌面截图，按系统给一张接近其默认壁纸色调的渐变。
Gradient _heroGradient(Peer p) {
  final s = p.platform.toLowerCase();
  if (s.contains('mac')) {
    return const LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: [0.0, 0.35, 0.62, 0.8, 1.0],
      colors: [
        Color(0xFF2B5DD9),
        Color(0xFF5F8BF0),
        Color(0xFFF2A65A),
        Color(0xFFF7C98C),
        Color(0xFF3A66D8)
      ],
    );
  }
  if (s.contains('android') || s.contains('ios')) {
    return const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xFFCFE0FA), Color(0xFFA9C4F0)],
    );
  }
  if (s.contains('linux')) {
    return const LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFF12343B), Color(0xFF1F6F78), Color(0xFF4FB3A9)],
    );
  }
  return const RadialGradient(
    center: Alignment(0.35, -0.1),
    radius: 1.1,
    stops: [0.0, 0.35, 0.75, 1.0],
    colors: [
      Color(0xFF3D7BFF),
      Color(0xFF1C3FBF),
      Color(0xFF0B1640),
      Color(0xFF070B1E)
    ],
  );
}

class _PowerButton extends StatefulWidget {
  final VoidCallback onTap;
  final bool busy;
  const _PowerButton({required this.onTap, this.busy = false});

  @override
  State<_PowerButton> createState() => _PowerButtonState();
}

class _PowerButtonState extends State<_PowerButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.busy ? tr('正在开机…') : tr('远程开机'),
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor:
            widget.busy ? SystemMouseCursors.basic : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.busy ? null : widget.onTap,
          child: AnimatedScale(
            duration: const Duration(milliseconds: 100),
            scale: _down ? 0.94 : (_hover ? 1.04 : 1),
            child: Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white.mdAlpha(0.92),
                border: Border.all(color: Colors.white, width: 1.5),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.mdAlpha(_hover ? 0.18 : 0.12),
                      blurRadius: 18,
                      offset: const Offset(0, 6)),
                ],
              ),
              child: Stack(alignment: Alignment.center, children: [
                if (widget.busy)
                  const SizedBox(
                    width: 64,
                    height: 64,
                    child: CircularProgressIndicator(
                        strokeWidth: 2.5, color: MdColors.accent),
                  ),
                MdOpenIcon(Icons.power_settings_new_rounded,
                    size: 32,
                    color: widget.busy
                        ? MdColors.accent.mdAlpha(0.55)
                        : MdColors.accent),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _Action extends StatefulWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  const _Action(
      {required this.icon,
      required this.label,
      required this.enabled,
      required this.onTap});

  @override
  State<_Action> createState() => _ActionState();
}

class _ActionState extends State<_Action> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled;
    final color = !enabled
        ? MdColors.actionDisabled
        : (_hover ? MdColors.textPrimary : MdColors.textSecondary);
    return Expanded(
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) {
          if (enabled) setState(() => _hover = true);
        },
        onExit: (_) {
          if (_hover) setState(() => _hover = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? widget.onTap : null,
          child: Container(
            height: double.infinity,
            color: enabled && _hover ? MdColors.sidebarBg : Colors.transparent,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                MdOpenIcon(widget.icon, size: MdWin.on ? 18 : 20, color: color),
                SizedBox(width: MdWin.on ? 10 : 6),
                Flexible(
                  child: Text(widget.label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, color: color)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GridButton extends StatefulWidget {
  final VoidCallback onTap;
  const _GridButton({required this.onTap});

  @override
  State<_GridButton> createState() => _GridButtonState();
}

class _GridButtonState extends State<_GridButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tr('更多工具'),
        waitDuration: const Duration(milliseconds: 400),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            onTap: widget.onTap,
            child: Container(
              width: 52,
              height: double.infinity,
              color: _hover ? MdColors.sidebarBg : Colors.transparent,
              child: Center(
                child: MdOpenIcon(Icons.grid_view_outlined,
                    size: MdWin.on ? 18 : 20,
                    color:
                        _hover ? MdColors.textPrimary : MdColors.textSecondary),
              ),
            ),
          ),
        ),
      );
}

class _Sep extends StatelessWidget {
  const _Sep();
  @override
  Widget build(BuildContext context) => Container(
      width: 1, height: 18, color: MdWin.on ? MdWin.toolSep : MdColors.divider);
}
