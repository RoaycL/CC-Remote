// Device detail: large preview card with quick actions underneath.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../theme.dart';

class DevicePage extends StatelessWidget {
  final Peer peer;
  const DevicePage({Key? key, required this.peer}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(40, 28, 40, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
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
    final online = peer.online;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: mdCard(color: Colors.white),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 600 / 240,
            child: _Hero(peer: peer),
          ),
          const Divider(height: 1, color: MdColors.cardBorder),
          SizedBox(
            height: 50,
            child: Row(
              children: [
                _Action(
                    icon: Icons.drive_folder_upload_outlined,
                    label: '文件传输',
                    enabled: online,
                    onTap: () =>
                        connect(context, peer.id, isFileTransfer: true)),
                const _Sep(),
                _Action(
                    icon: Icons.ondemand_video_outlined,
                    label: '观看模式',
                    enabled: false,
                    tooltip: '即将支持：连接后在工具栏切换"仅查看"',
                    onTap: () {}),
                const _Sep(),
                _Action(
                    icon: Icons.terminal_outlined,
                    label: '终端',
                    enabled: online,
                    onTap: () => connect(context, peer.id, isTerminal: true)),
                const _Sep(),
                _Action(
                    icon: Icons.swap_horiz_rounded,
                    label: '端口映射',
                    enabled: online,
                    onTap: () =>
                        connect(context, peer.id, isTcpTunneling: true)),
                const _Sep(),
                SizedBox(
                  width: 50,
                  child: Icon(Icons.grid_view_rounded,
                      size: 18,
                      color: online
                          ? MdColors.textPrimary
                          : MdColors.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Top area of the preview card. We have no remote screenshot, so show a soft
/// gradient with the platform glyph and the primary "connect" action.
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
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: online ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: online ? () => connect(context, p.id) : null,
        child: Container(
          decoration: BoxDecoration(
            gradient: online
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFFDCE8FB), Color(0xFFB9D0F7)])
                : const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xFFF7F7F8), Color(0xFFDADBDE)]),
          ),
          child: Stack(
            children: [
              Center(
                child: Icon(mdPlatformIcon(p),
                    size: 72,
                    color: online
                        ? MdColors.accent.withValues(alpha: 0.35)
                        : Colors.black.withValues(alpha: 0.06)),
              ),
              if (online)
                Center(
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 150),
                    opacity: _hover ? 1 : 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 22, vertical: 10),
                      decoration: BoxDecoration(
                        color: MdColors.accent,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Text('远程控制',
                          style: TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              Positioned(
                left: 14,
                bottom: 10,
                child: Text('ID ${formatID(p.id)}',
                    style: TextStyle(
                        fontSize: 12,
                        color: online
                            ? MdColors.textSecondary
                            : MdColors.textTertiary)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final String? tooltip;
  final VoidCallback onTap;
  const _Action(
      {required this.icon,
      required this.label,
      required this.enabled,
      required this.onTap,
      this.tooltip});

  @override
  Widget build(BuildContext context) {
    final color = enabled ? MdColors.textPrimary : MdColors.textTertiary;
    Widget child = InkWell(
      onTap: enabled ? onTap : null,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(fontSize: 14, color: color)),
        ],
      ),
    );
    if (tooltip != null) child = Tooltip(message: tooltip!, child: child);
    return Expanded(child: child);
  }
}

class _Sep extends StatelessWidget {
  const _Sep();
  @override
  Widget build(BuildContext context) => Container(
      width: 1, height: 18, color: MdColors.cardBorder);
}
