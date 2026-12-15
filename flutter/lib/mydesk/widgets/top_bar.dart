import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../theme.dart';
import 'home_tools.dart';
import 'window_chrome.dart';

class MdTopBar extends StatelessWidget {
  final String title;
  final Peer? peer;
  final VoidCallback onAccount;
  final VoidCallback onDevices;
  final VoidCallback? onPeerRemoved;
  const MdTopBar({
    Key? key,
    required this.title,
    required this.onAccount,
    required this.onDevices,
    this.peer,
    this.onPeerRemoved,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final offline = peer != null && !peer!.online;
    final chrome = mdUseWindowChrome;
    final pageTitle = Row(
      children: [
        const SizedBox(width: 36),
        if (peer != null) ...[
          _StatusPill(online: peer!.online),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Text(
            title,
            overflow: TextOverflow.ellipsis,
            style: offline
                ? MdText.title.copyWith(color: MdColors.textSecondary)
                : MdText.title,
          ),
        ),
        if (peer != null) ...[
          const SizedBox(width: 4),
          _PeerMoreButton(peer: peer!, onRemoved: onPeerRemoved),
        ],
      ],
    );
    return ColoredBox(
      color: chrome ? MdColors.sidebarBg : Colors.transparent,
      child: SizedBox(
        height: MdSizes.topBarHeight,
        child: Row(
          children: [
            Expanded(
              child: chrome
                  ? MdWindowDragArea(
                      child: SizedBox(
                        height: MdSizes.topBarHeight,
                        child: pageTitle,
                      ),
                    )
                  : pageTitle,
            ),
            MdHomeTools(
              glass: isMacOS,
              onAccount: onAccount,
              onDevices: onDevices,
            ),
            if (chrome) const MdWindowActions() else const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  final bool online;
  const _StatusPill({required this.online});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 24,
      padding: EdgeInsets.symmetric(horizontal: online ? 9 : 10),
      decoration: BoxDecoration(
        color: online ? MdColors.pillDark : MdColors.pillGrey,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (online) ...[
            const CircleAvatar(radius: 3, backgroundColor: MdColors.online),
            const SizedBox(width: 5),
          ],
          Text(
            online ? '在线' : '离线',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: online ? Colors.white : MdColors.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _PeerMoreButton extends StatefulWidget {
  final Peer peer;
  final VoidCallback? onRemoved;
  const _PeerMoreButton({required this.peer, this.onRemoved});

  @override
  State<_PeerMoreButton> createState() => _PeerMoreButtonState();
}

class _PeerMoreButtonState extends State<_PeerMoreButton> {
  bool _hover = false;

  Future<void> _onSelected(String action) async {
    final p = widget.peer;
    switch (action) {
      case 'copy':
        await Clipboard.setData(ClipboardData(text: formatID(p.id)));
        showToast('已复制设备 ID');
        break;
      case 'fav':
        final added = await MdDevices.instance.toggleFavorite(p.id);
        showToast(added ? '已加入收藏' : '已取消收藏');
        break;
      case 'rename':
        await _showRenameDialog(p);
        break;
      case 'remove':
        await _showRemoveDialog(p);
        break;
    }
  }

  Future<void> _showRenameDialog(Peer p) async {
    final ctrl = TextEditingController(text: p.alias);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改备注名', style: MdText.h2),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: MdText.body,
          decoration: const InputDecoration(
            hintText: '留空则显示设备默认名称',
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (res != null) {
      await MdDevices.instance.renamePeer(p.id, res);
    }
  }

  Future<void> _showRemoveDialog(Peer p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除设备', style: MdText.h2),
        content: Text('确定从列表中移除「${mdDisplayName(p)}」吗？', style: MdText.body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await MdDevices.instance.removePeer(p.id);
      widget.onRemoved?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isFav = MdDevices.instance.isFavorite(widget.peer.id);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: PopupMenuButton<String>(
        tooltip: '更多操作',
        offset: const Offset(0, 32),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: MdColors.cardBorder),
        ),
        onSelected: _onSelected,
        itemBuilder: (_) => [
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
          const PopupMenuItem(
            value: 'rename',
            height: 36,
            child: Text('修改备注名', style: MdText.body),
          ),
          const PopupMenuDivider(height: 8),
          PopupMenuItem(
            value: 'remove',
            height: 36,
            child: Text(
              '移除设备',
              style: MdText.body.copyWith(color: Colors.redAccent),
            ),
          ),
        ],
        child: Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            color: _hover ? MdColors.sidebarHover : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: const Icon(
            Icons.more_vert,
            size: 18,
            color: MdColors.textSecondary,
          ),
        ),
      ),
    );
  }
}
