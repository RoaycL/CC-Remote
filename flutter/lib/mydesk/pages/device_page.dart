// Device detail: large preview card with quick actions underneath.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../theme.dart';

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
      decoration: mdCard(
        color: Colors.white,
        boxShadow: const [
          BoxShadow(
            color: Color(0x0A000000),
            blurRadius: 10,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 16 / 8.2,
            child: _Hero(peer: peer),
          ),
          const Divider(height: 1, thickness: 1, color: MdColors.cardBorder),
          SizedBox(
            height: 52,
            child: Row(
              children: [
                _Action(
                    icon: Icons.drive_folder_upload_outlined,
                    label: '文件传输',
                    enabled: online,
                    onTap: () =>
                        mdConnect(context, peer.id, isFileTransfer: true)),
                const _Sep(),
                _Action(
                    icon: Icons.ondemand_video_outlined,
                    label: '观看模式',
                    enabled: online,
                    onTap: () => mdConnect(context, peer.id, viewOnly: true)),
                const _Sep(),
                _Action(
                    icon: Icons.terminal_outlined,
                    label: '终端',
                    enabled: online,
                    onTap: () => mdConnect(context, peer.id, isTerminal: true)),
                const _Sep(),
                _Action(
                    icon: Icons.swap_horiz_rounded,
                    label: '端口映射',
                    enabled: online,
                    onTap: () =>
                        mdConnect(context, peer.id, isTcpTunneling: true)),
                const _Sep(),
                _MoreActionsButton(peer: peer),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Top area of the preview card. We have no remote screenshot, so show a soft
/// wallpaper-like gradient with the platform glyph and the primary connect action.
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
                      Color(0xFF8AB5F7),
                    ],
                  )
                : const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.0, 0.45, 1.0],
                    colors: [
                      Color(0xFFF9F9FA),
                      Color(0xFFF4F5F7),
                      Color(0xFFB5B7BC),
                    ],
                  ),
          ),
          child: Stack(
            children: [
              if (online) ...[
                Positioned(
                  right: -40,
                  top: -50,
                  child: Container(
                    width: 240,
                    height: 240,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.white.withValues(alpha: 0.22),
                    ),
                  ),
                ),
                Positioned(
                  left: -30,
                  bottom: -60,
                  child: Container(
                    width: 220,
                    height: 220,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: MdColors.accent.withValues(alpha: 0.14),
                    ),
                  ),
                ),
              ],
              Center(
                child: Icon(
                  mdPlatformIcon(p),
                  size: 68,
                  color: online
                      ? Colors.white.withValues(alpha: 0.55)
                      : Colors.black.withValues(alpha: 0.05),
                ),
              ),
              if (online)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  color: _hover
                      ? Colors.black.withValues(alpha: 0.12)
                      : Colors.transparent,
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
                        borderRadius: BorderRadius.circular(22),
                        boxShadow: [
                          BoxShadow(
                            color: MdColors.accent.withValues(alpha: 0.35),
                            blurRadius: 12,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.desktop_windows_outlined,
                              size: 16, color: Colors.white),
                          SizedBox(width: 6),
                          Text(
                            '远程控制',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Positioned(
                left: 14,
                bottom: 10,
                child: Text(
                  'ID ${formatID(p.id)}',
                  style: TextStyle(
                    fontSize: 12,
                    color: online
                        ? MdColors.textPrimary.withValues(alpha: 0.6)
                        : MdColors.textMuted.withValues(alpha: 0.75),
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

class _Action extends StatefulWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  const _Action({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
  });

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
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w400,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MoreActionsButton extends StatefulWidget {
  final Peer peer;
  const _MoreActionsButton({required this.peer});

  @override
  State<_MoreActionsButton> createState() => _MoreActionsButtonState();
}

class _MoreActionsButtonState extends State<_MoreActionsButton> {
  bool _hover = false;

  Future<void> _onSelected(String action) async {
    final p = widget.peer;
    switch (action) {
      case 'control':
        await mdConnect(context, p.id);
        break;
      case 'copy':
        await Clipboard.setData(ClipboardData(text: formatID(p.id)));
        showToast('已复制设备 ID');
        break;
      case 'fav':
        final added = await MdDevices.instance.toggleFavorite(p.id);
        showToast(added ? '已加入收藏' : '已取消收藏');
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    final isFav = MdDevices.instance.isFavorite(p.id);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: PopupMenuButton<String>(
        tooltip: '更多功能',
        offset: const Offset(0, 48),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: MdColors.cardBorder),
        ),
        onSelected: _onSelected,
        itemBuilder: (_) => [
          if (p.online)
            const PopupMenuItem(
              value: 'control',
              height: 36,
              child: Text('远程控制', style: MdText.body),
            ),
          const PopupMenuItem(
            value: 'copy',
            height: 36,
            child: Text('复制设备 ID', style: MdText.body),
          ),
          PopupMenuItem(
            value: 'fav',
            height: 36,
            child: Text(isFav ? '取消收藏' : '收藏设备', style: MdText.body),
          ),
        ],
        child: Container(
          width: 52,
          height: double.infinity,
          color: _hover ? MdColors.sidebarBg : Colors.transparent,
          child: Icon(
            Icons.grid_view_outlined,
            size: 18,
            color: p.online
                ? (_hover ? MdColors.textPrimary : MdColors.textSecondary)
                : MdColors.textMuted,
          ),
        ),
      ),
    );
  }
}

class _Sep extends StatelessWidget {
  const _Sep();
  @override
  Widget build(BuildContext context) =>
      Container(width: 1, height: 18, color: MdColors.divider);
}
