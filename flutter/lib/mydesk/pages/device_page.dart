// Device detail: preview card (进入桌面 / 远程开机) with the pinned tool strip.
import '../wake/wake_model.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../devices/device_actions.dart';
import '../theme.dart';
import '../widgets/device_sheets.dart';
import '../i18n/i18n.dart';

class DevicePage extends StatelessWidget {
  final Peer peer;
  const DevicePage({Key? key, required this.peer}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(36, 24, 36, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: _PreviewCard(peer: peer),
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
      decoration: mdCard(
        color: Colors.white,
        boxShadow: const [
          BoxShadow(
              color: Color(0x0A000000), blurRadius: 10, offset: Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(aspectRatio: 16 / 8.2, child: _Hero(peer: peer)),
          const Divider(height: 1, thickness: 1, color: MdColors.cardBorder),
          SizedBox(
            height: 52,
            child: AnimatedBuilder(
              animation: Listenable.merge([actions, MdWake.instance]),
              builder: (context, _) {
                // Wake can also go through an agent on the peer's LAN, which
                // the local support check doesn't know about.
                final tools = actions.pinned
                    .where((t) =>
                        t == MdTool.wakeOnLan || actions.isSupported(peer, t))
                    .toList();
                return Row(children: [
                  for (var i = 0; i < tools.length; i++) ...[
                    if (i > 0) const _Sep(),
                    _Action(
                      icon: mdToolIcon(tools[i]),
                      label: mdToolLabel(tools[i]),
                      enabled: tools[i] == MdTool.wakeOnLan
                          ? mdCanWake(peer)
                          : actions.isEnabled(peer, tools[i]),
                      onTap: () => tools[i] == MdTool.wakeOnLan
                          ? mdWakePeer(context, peer)
                          : actions.run(context, peer, tools[i]),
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
    final online = p.online;
    return AnimatedBuilder(
      animation: MdWake.instance,
      builder: (context, _) => _build(context, p, online),
    );
  }

  Widget _build(BuildContext context, Peer p, bool deviceOnline) {
    // 本机只展示信息，不能远程控制自己
    final isSelf = p.id == MdDevices.instance.selfId;
    final online = deviceOnline && !isSelf;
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
      cursor: online ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: online ? () => mdConnect(context, p.id) : null,
        child: Container(
          decoration: BoxDecoration(
            gradient: online
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    stops: [0.0, 0.55, 1.0],
                    colors: [
                      Color(0xFFDCEAFE),
                      Color(0xFFB5D2FC),
                      Color(0xFF8AB5F7)
                    ],
                  )
                : const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.0, 0.5, 1.0],
                    colors: [
                      Color(0xFFF3F4F6),
                      Color(0xFFE6E8EC),
                      Color(0xFFC9CCD2)
                    ],
                  ),
          ),
          child: Stack(children: [
            if (online) ...[
              Positioned(
                right: -40,
                top: -50,
                child: _Blob(240, Colors.white.mdAlpha(0.22)),
              ),
              Positioned(
                left: -30,
                bottom: -60,
                child: _Blob(220, MdColors.accent.mdAlpha(0.14)),
              ),
            ],
            if (!canWake)
              Center(
                child: Icon(
                  mdPlatformIcon(p),
                  size: 68,
                  color: online
                      ? Colors.white.mdAlpha(0.55)
                      : Colors.black.mdAlpha(0.06),
                ),
              ),
            if (online)
              AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                color: _hover ? Colors.black.mdAlpha(0.10) : Colors.transparent,
              ),
            if (online)
              Align(
                alignment: const Alignment(0, 0.55),
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 150),
                  offset: Offset(_hover ? 0.03 : 0, 0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(tr('进入桌面'),
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            shadows: [
                              Shadow(color: Color(0x33000000), blurRadius: 6)
                            ],
                          )),
                      SizedBox(width: 8),
                      Icon(Icons.arrow_forward_rounded,
                          size: 18, color: Colors.white),
                    ],
                  ),
                ),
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
                    style: TextStyle(fontSize: 12, color: MdColors.textMuted)),
              ),
            if (!online && !canWake && !isSelf)
              Align(
                alignment: Alignment(0, 0.62),
                child: Text(tr('设备离线，开机后会自动显示为在线'),
                    style: TextStyle(fontSize: 12, color: MdColors.textMuted)),
              ),
            Positioned(
              left: 14,
              bottom: 10,
              child: Text(
                'ID ${formatID(p.id)}',
                style: TextStyle(
                  fontSize: 12,
                  color: online
                      ? MdColors.textPrimary.mdAlpha(0.6)
                      : MdColors.textMuted.mdAlpha(0.75),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _Blob extends StatelessWidget {
  final double size;
  final Color color;
  const _Blob(this.size, this.color);

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(shape: BoxShape.circle, color: color),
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
                Icon(Icons.power_settings_new_rounded,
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
                Icon(widget.icon, size: 17, color: color),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(widget.label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.5, color: color)),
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
              child: Icon(Icons.grid_view_outlined,
                  size: 18,
                  color:
                      _hover ? MdColors.textPrimary : MdColors.textSecondary),
            ),
          ),
        ),
      );
}

class _Sep extends StatelessWidget {
  const _Sep();
  @override
  Widget build(BuildContext context) =>
      Container(width: 1, height: 18, color: MdColors.divider);
}
