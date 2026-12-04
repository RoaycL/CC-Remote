// 「被控中」 panel on a device page (UU style): a light blue bar saying how
// many of my devices are controlling this one, 「断开所有远控」, and an
// expandable list of the controllers with 「断开远控」 per session.
import 'dart:async';

import 'package:flutter/material.dart';

import '../i18n/i18n.dart';
import '../remote_sessions/remote_sessions.dart';
import '../theme.dart';

const _kBar = Color(0xFFEDF4FF);
const _kBarBorder = Color(0xFFD5E4FF);
const _kBlue = Color(0xFF2F7CF6);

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
      animation: MdRemoteSessions.instance,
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
        final target = widget.isSelf ? tr('此电脑') : tr('此设备');
        final headline = controllers > 0
            ? tr('当前有 {0} 台本账号设备正在控制{1}', [controllers, target])
            : tr('当前有 {0} 个远程连接正在控制{1}', [sessions.length, target]);
        return Container(
          margin: const EdgeInsets.only(bottom: 14),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(MdSizes.radius),
            border: Border.all(color: _kBarBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Bar(
                headline: headline,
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
                              _GroupLabel(tr('其他设备')),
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
          height: 44,
          color: _kBar,
          padding: const EdgeInsets.only(left: 14, right: 8),
          child: Row(
            children: [
              const _LiveDot(),
              const SizedBox(width: 10),
              Expanded(
                child: Text(headline,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: MdColors.textPrimary)),
              ),
              _TextAction(
                label: busy ? tr('正在断开…') : tr('断开所有远控'),
                onTap: busy ? null : onDisconnectAll,
              ),
              const SizedBox(width: 2),
              AnimatedRotation(
                turns: expanded ? 0.5 : 0,
                duration: const Duration(milliseconds: 180),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(Icons.keyboard_arrow_down_rounded,
                      size: 20, color: MdColors.textMuted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small pulsing blue dot: something is live right now.
class _LiveDot extends StatefulWidget {
  const _LiveDot();

  @override
  State<_LiveDot> createState() => _LiveDotState();
}

class _LiveDotState extends State<_LiveDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1400))
    ..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 18,
      height: 18,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => Stack(alignment: Alignment.center, children: [
          Container(
            width: 8 + 10 * _c.value,
            height: 8 + 10 * _c.value,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: _kBlue.mdAlpha(0.28 * (1 - _c.value)),
            ),
          ),
          Container(
            width: 8,
            height: 8,
            decoration:
                const BoxDecoration(shape: BoxShape.circle, color: _kBlue),
          ),
        ]),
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

  @override
  Widget build(BuildContext context) {
    final name = session.controllerName.isNotEmpty
        ? session.controllerName
        : session.controllerId;
    return SizedBox(
      height: 52,
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: MdColors.accentSoft,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(mdRemotePlatformIcon(session.platform),
                size: 16, color: MdColors.accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MdText.item),
                const SizedBox(height: 2),
                Text(
                  '${mdRemoteSessionType(session.type)} · '
                  '${tr('已连接 {0}', [_elapsed(session.startedAt)])}',
                  style: const TextStyle(
                      fontSize: 12,
                      color: MdColors.textTertiary,
                      fontFeatures: [FontFeature.tabularFigures()]),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          _OutlineButton(
            label: busy ? tr('正在断开…') : tr('断开远控'),
            onTap: busy ? null : onDisconnect,
          ),
        ],
      ),
    );
  }
}

class _TextAction extends StatefulWidget {
  final String label;
  final VoidCallback? onTap;
  const _TextAction({required this.label, this.onTap});

  @override
  State<_TextAction> createState() => _TextActionState();
}

class _TextActionState extends State<_TextAction> {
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
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hover && enabled ? _kBlue.mdAlpha(0.08) : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(widget.label,
              style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: enabled ? _kBlue : MdColors.textTertiary)),
        ),
      ),
    );
  }
}

class _OutlineButton extends StatefulWidget {
  final String label;
  final VoidCallback? onTap;
  const _OutlineButton({required this.label, this.onTap});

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
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hover && enabled ? const Color(0xFFF5F8FF) : Colors.white,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
                color: _hover && enabled ? _kBarBorder : MdColors.cardBorder),
          ),
          child: Text(widget.label,
              style: TextStyle(
                  fontSize: 12.5,
                  color:
                      enabled ? MdColors.textPrimary : MdColors.textTertiary)),
        ),
      ),
    );
  }
}
