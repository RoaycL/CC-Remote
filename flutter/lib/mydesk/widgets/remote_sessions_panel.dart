// 「被控中」 panel on a device page (UU style): a light blue bar saying how
// many of my devices are controlling this one, 「断开所有远控」, and an
// expandable list of the controllers with 「断开远控」 per session.
import 'dart:async';

import 'package:flutter/material.dart';

import '../i18n/i18n.dart';
import '../remote_sessions/remote_sessions.dart';
import '../theme.dart';
import '../devices.dart';
import 'remote_config_guard.dart';

// UU 4.50: #DEF0FF bar, #D6EDFF border.
const _kBar = Color(0xFFDEF0FF);
const _kBarBorder = Color(0xFFD6EDFF);
const _kBlue = MdColors.accent;

String mdRemoteControllerName(MdRemoteSession session) {
  if (!session.sameAccount) {
    return session.controllerName.isNotEmpty
        ? session.controllerName
        : session.controllerId;
  }
  final peer = MdDevices.instance.byId(session.controllerId);
  if (peer == null || (peer.alias.isEmpty && peer.hostname.isEmpty)) {
    return session.controllerId;
  }
  return mdDisplayName(peer);
}

String mdRemoteSessionType(String type) {
  switch (type) {
    case 'file':
      return tr('文件传输');
    case 'terminal':
      return tr('终端');
    case 'view':
      return tr('仅查看');
    case 'port-forward':
      return tr('端口转发');
    default:
      return tr('远程控制');
  }
}

IconData mdRemotePlatformIcon(String platform) {
  final s = platform.toLowerCase();
  if (s.contains('mac')) return Icons.apple;
  if (s.contains('ios')) return Icons.phone_iphone;
  if (s.contains('android')) return Icons.android;
  if (s.contains('linux')) return Icons.terminal;
  if (s.contains('web')) return Icons.language_rounded;
  return Icons.window;
}

/// Shows nothing unless [deviceId] currently has incoming sessions. Polls the
/// account's session index while it is on screen.
class MdRemoteSessionsPanel extends StatefulWidget {
  final String deviceId;
  final bool isSelf;
  const MdRemoteSessionsPanel(
      {super.key, required this.deviceId, this.isSelf = false});

  @override
  State<MdRemoteSessionsPanel> createState() => _MdRemoteSessionsPanelState();
}

class _MdRemoteSessionsPanelState extends State<MdRemoteSessionsPanel> {
  bool _expanded = false;
  final Set<String> _pending = {};
  bool _pendingAll = false;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    MdRemoteSessions.instance.watch();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_expanded && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    MdRemoteSessions.instance.unwatch();
    super.dispose();
  }

  Future<void> _disconnect({String? sessionId}) async {
    setState(() {
      if (sessionId == null) {
        _pendingAll = true;
      } else {
        _pending.add(sessionId);
      }
    });
    final ok = await MdRemoteSessions.instance
        .disconnect(widget.deviceId, sessionId: sessionId);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _pendingAll = false;
        if (sessionId != null) _pending.remove(sessionId);
      });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        width: 280,
        content: Text(tr('断开失败，请稍后重试')),
      ));
      return;
    }
    // The device confirms through its next report; give up waiting after a
    // while so the buttons come back if it never does.
    Future.delayed(const Duration(seconds: 12), () {
      if (!mounted) return;
      setState(() {
        _pendingAll = false;
        if (sessionId != null) _pending.remove(sessionId);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      // Online changes hide or restore the panel (sessionsOf checks them).
      animation: Listenable.merge([MdRemoteSessions.instance, MdDevices.instance]),
      builder: (context, _) {
        final sessions = MdRemoteSessions.instance.sessionsOf(widget.deviceId);
        final live = sessions.map((s) => s.id).toSet();
        _pending.removeWhere((id) => !live.contains(id));
        if (sessions.isEmpty) {
          _pendingAll = false;
          _expanded = false;
          return const SizedBox.shrink();
        }
        final mine = sessions.where((s) => s.sameAccount).toList();
        final others = sessions.where((s) => !s.sameAccount).toList();
        final controllers = mine.map((s) => s.controllerId).toSet().length;
        // UU says 「此电脑」 for every computer, not only this one.
        final target = tr('此电脑');
        // UU 4.50 (GameViewer.exe strings): 本账号设备 / 外部设备 / 设备.
        final external = others.map((s) => s.controllerId).toSet().length;
        final headline = external == 0
            ? tr('当前有 {0} 台本账号设备正在控制{1}', [controllers, target])
            : controllers == 0
                ? tr('当前有 {0} 台外部设备正在控制{1}', [external, target])
                : tr('当前有 {0} 台设备正在控制{1}', [controllers + external, target]);
        // UU: 「被控中 | 本机正在控制此电脑」 when this computer is the controller.
        final selfId = MdDevices.instance.selfId;
        final byMe = selfId.isNotEmpty &&
            sessions.every((s) => s.controllerId == selfId);
        final detail = byMe ? tr('本机正在控制{0}', [target]) : headline;
        return Container(
          margin: EdgeInsets.only(bottom: MdWin.on ? 16 : 14),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(MdWin.on ? 4 : MdSizes.radius),
            border: Border.all(color: _kBarBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Bar(
                headline: detail,
                expanded: _expanded,
                busy: _pendingAll,
                onToggle: () => setState(() => _expanded = !_expanded),
                onDisconnectAll: () => _disconnect(),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                alignment: Alignment.topCenter,
                child: !_expanded
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(16, 6, 12, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (mine.isNotEmpty) ...[
                              _GroupLabel(tr('本账号设备')),
                              for (final s in mine)
                                _SessionRow(
                                  session: s,
                                  busy: _pendingAll || _pending.contains(s.id),
                                  onDisconnect: () =>
                                      _disconnect(sessionId: s.id),
                                ),
                            ],
                            if (others.isNotEmpty) ...[
                              _GroupLabel(tr('外部设备')),
                              for (final s in others)
                                _SessionRow(
                                  session: s,
                                  busy: _pendingAll || _pending.contains(s.id),
                                  onDisconnect: () =>
                                      _disconnect(sessionId: s.id),
                                ),
                            ],
                          ],
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Bar extends StatelessWidget {
  final String headline;
  final bool expanded;
  final bool busy;
  final VoidCallback onToggle;
  final VoidCallback onDisconnectAll;

  const _Bar({
    required this.headline,
    required this.expanded,
    required this.busy,
    required this.onToggle,
    required this.onDisconnectAll,
  });

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onToggle,
        child: Container(
          // UU (Windows): 56 high; 18 px icon 17 in, 16 px bold 「被控中」,
          // 14 px detail, outlined button, chevron 15 from the edge.
          height: MdWin.on ? 56 : 44,
          color: _kBar,
          padding: const EdgeInsets.only(left: 16, right: 12),
          child: Row(
            children: [
              const Icon(Icons.screen_share_outlined, size: 18, color: _kBlue),
              const SizedBox(width: 10),
              Text(tr('被控中'),
                  style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: _kBlue)),
              const SizedBox(width: 12),
              Container(width: 1, height: 14, color: _kBlue.mdAlpha(0.3)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(headline,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, color: _kBlue)),
              ),
              mdRemoteConfigGuard(_OutlineButton(
                label: busy ? tr('正在断开…') : tr('断开所有远控'),
                height: 24,
                onTap: busy ? null : onDisconnectAll,
              )),
              const SizedBox(width: 8),
              AnimatedRotation(
                turns: expanded ? 0.5 : 0,
                duration: const Duration(milliseconds: 180),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(Icons.keyboard_arrow_down_rounded,
                      size: 18, color: _kBlue),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupLabel extends StatelessWidget {
  final String text;
  const _GroupLabel(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 2),
        child: Text(text,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: MdColors.textTertiary)),
      );
}

class _SessionRow extends StatelessWidget {
  final MdRemoteSession session;
  final bool busy;
  final VoidCallback onDisconnect;

  const _SessionRow(
      {required this.session, required this.busy, required this.onDisconnect});

  static String _elapsed(DateTime since) {
    var d = DateTime.now().toUtc().difference(since.toUtc());
    if (d.isNegative) d = Duration.zero;
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  static Widget _tag(String text, {required bool filled}) => Container(
        height: 18,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: filled ? MdColors.accentSoft : null,
          border: filled ? null : Border.all(color: const Color(0xFFC9CDD4)),
          borderRadius: BorderRadius.circular(2),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 11,
                height: 1.1,
                color: filled ? MdColors.accent : MdColors.textSecondary)),
      );

  @override
  Widget build(BuildContext context) {
    final name = mdRemoteControllerName(session);
    final selfId = MdDevices.instance.selfId;
    final isMe = selfId.isNotEmpty && session.controllerId == selfId;
    // UU: 40 px solid platform tile; name with a 「本机」 tag when this
    // computer is the controller; outlined type tag and 连接时长 below.
    return SizedBox(
      height: 58,
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: MdColors.accent,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Icon(mdRemotePlatformIcon(session.platform),
                size: 24, color: Colors.white),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Flexible(
                    child: Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 15, color: MdColors.textPrimary)),
                  ),
                  if (isMe) ...[
                    const SizedBox(width: 6),
                    _tag(tr('本机'), filled: true),
                  ],
                ]),
                const SizedBox(height: 4),
                Row(children: [
                  _tag(mdRemoteSessionType(session.type), filled: false),
                  const SizedBox(width: 6),
                  Text(
                    tr('连接时长 {0}', [_elapsed(session.startedAt)]),
                    style: const TextStyle(
                        fontSize: 12,
                        color: MdColors.textSecondary,
                        fontFeatures: [FontFeature.tabularFigures()]),
                  ),
                ]),
              ],
            ),
          ),
          const SizedBox(width: 12),
          mdRemoteConfigGuard(_OutlineButton(
            label: busy ? tr('正在断开…') : tr('断开远控'),
            // UU disconnect_btn_normal.svg: 80×28.
            minWidth: 80,
            onTap: busy ? null : onDisconnect,
          )),
        ],
      ),
    );
  }
}

class _OutlineButton extends StatefulWidget {
  final String label;
  final VoidCallback? onTap;
  final double height;
  final double minWidth;
  const _OutlineButton(
      {required this.label, this.onTap, this.height = 28, this.minWidth = 0});

  @override
  State<_OutlineButton> createState() => _OutlineButtonState();
}

class _OutlineButtonState extends State<_OutlineButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: widget.height,
          constraints: BoxConstraints(minWidth: widget.minWidth),
          padding:
              EdgeInsets.symmetric(horizontal: widget.height < 28 ? 8 : 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hover && enabled ? const Color(0xFFF5F8FF) : Colors.white,
            borderRadius: BorderRadius.circular(MdWin.on ? 4 : 6),
            border: Border.all(
                color:
                    _hover && enabled ? _kBarBorder : const Color(0xFFC3C8D0)),
          ),
          child: Text(widget.label,
              style: TextStyle(
                  fontSize: widget.height < 28 ? 13 : 13,
                  color:
                      enabled ? MdColors.textPrimary : MdColors.textTertiary)),
        ),
      ),
    );
  }
}
