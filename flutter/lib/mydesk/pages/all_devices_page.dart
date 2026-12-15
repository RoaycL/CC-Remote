// "All devices": grouped list (computers / phones & tablets).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../theme.dart';
import 'logged_out_devices.dart';

class AllDevicesPage extends StatefulWidget {
  final List<Peer> peers;
  final ValueChanged<Peer> onOpen;
  final bool grouped;
  final bool needsLogin;
  final String emptyHint;
  const AllDevicesPage({
    Key? key,
    required this.peers,
    required this.onOpen,
    this.grouped = true,
    this.needsLogin = false,
    this.emptyHint = '还没有设备。连接过的设备、收藏和地址簿里的设备会显示在这里。',
  }) : super(key: key);

  @override
  State<AllDevicesPage> createState() => _AllDevicesPageState();
}

class _AllDevicesPageState extends State<AllDevicesPage> {
  bool _tipClosed = false;
  final _open = <MdDeviceKind, bool>{
    MdDeviceKind.computer: true,
    MdDeviceKind.mobile: true,
  };

  List<Peer> _peersWithSelf() {
    final selfId = MdDevices.instance.selfId;
    if (!widget.grouped || selfId.isEmpty) return widget.peers;
    final existingIdx = widget.peers.indexWhere((p) => p.id == selfId);
    if (existingIdx >= 0) {
      final list = List<Peer>.from(widget.peers);
      final self = list.removeAt(existingIdx);
      list.insert(0, self);
      return list;
    }
    final self = MdDevices.instance.selfPeer();
    if (self == null) return widget.peers;
    return [self, ...widget.peers];
  }

  @override
  Widget build(BuildContext context) {
    if (widget.needsLogin) return const MdLoggedOutDevices();
    final peers = _peersWithSelf();
    final children = <Widget>[];
    if (widget.grouped && !_tipClosed) {
      children.add(_Tip(onClose: () => setState(() => _tipClosed = true)));
      children.add(const SizedBox(height: 18));
    }
    if (peers.isEmpty) {
      children.add(_EmptyState(
        icon: widget.grouped
            ? Icons.devices_other_outlined
            : Icons.bookmark_border_rounded,
        title: widget.grouped ? '暂无设备' : '暂无收藏设备',
        hint: widget.emptyHint,
      ));
    } else if (!widget.grouped) {
      children.addAll(peers.map(_row));
    } else {
      for (final kind in MdDeviceKind.values) {
        final list = peers.where((p) => mdKindOf(p) == kind).toList();
        if (list.isEmpty) continue;
        final open = _open[kind] ?? true;
        children.add(_GroupHeader(
          label: kind == MdDeviceKind.computer ? '电脑' : '手机/平板',
          count: list.length,
          open: open,
          onTap: () => setState(() => _open[kind] = !open),
        ));
        if (open) {
          children.add(const SizedBox(height: 6));
          children.addAll(list.map(_row));
        }
        children.add(const SizedBox(height: 16));
      }
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(36, 24, 36, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ),
    );
  }

  Widget _row(Peer p) => _DeviceRow(peer: p, onOpen: () => widget.onOpen(p));
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.hint,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 56),
      child: Column(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: const BoxDecoration(
              color: MdColors.sidebarBg,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 26, color: MdColors.textTertiary),
          ),
          const SizedBox(height: 14),
          Text(title, style: MdText.title),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Text(
              hint,
              textAlign: TextAlign.center,
              style: MdText.caption.copyWith(height: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}

class _Tip extends StatefulWidget {
  final VoidCallback onClose;
  const _Tip({required this.onClose});

  @override
  State<_Tip> createState() => _TipState();
}

class _TipState extends State<_Tip> {
  bool _closeHover = false;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
      decoration: mdCard(),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(Icons.info, size: 17, color: MdColors.accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '添加你的其他设备',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: MdColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '在其他设备上安装 MyDesk 并登录同一账号，或将常用设备加入收藏，即可快速进行远程控制和文件传输。',
                  style: MdText.caption.copyWith(fontSize: 12.5, height: 1.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _closeHover = true),
            onExit: (_) => setState(() => _closeHover = false),
            child: GestureDetector(
              onTap: widget.onClose,
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: _closeHover ? MdColors.sidebarHover : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.close,
                  size: 15,
                  color: MdColors.textMuted,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GroupHeader extends StatefulWidget {
  final String label;
  final int count;
  final bool open;
  final VoidCallback onTap;
  const _GroupHeader({
    required this.label,
    required this.count,
    required this.open,
    required this.onTap,
  });

  @override
  State<_GroupHeader> createState() => _GroupHeaderState();
}

class _GroupHeaderState extends State<_GroupHeader> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          decoration: BoxDecoration(
            color: _hover ? MdColors.sidebarBg : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Icon(
                widget.open
                    ? Icons.keyboard_arrow_down_rounded
                    : Icons.keyboard_arrow_right_rounded,
                size: 18,
                color: MdColors.textSecondary,
              ),
              const SizedBox(width: 4),
              Text(
                widget.label,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: MdColors.textPrimary,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${widget.count}',
                style: const TextStyle(
                  fontSize: 13,
                  color: MdColors.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceRow extends StatefulWidget {
  final Peer peer;
  final VoidCallback onOpen;
  const _DeviceRow({required this.peer, required this.onOpen});

  @override
  State<_DeviceRow> createState() => _DeviceRowState();
}

class _DeviceRowState extends State<_DeviceRow> {
  bool _hover = false;

  void _showInfo(Peer p, bool isSelf) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: MdColors.accent,
                borderRadius: BorderRadius.circular(7),
              ),
              child: Icon(mdPlatformIcon(p), size: 16, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                mdDisplayName(p),
                overflow: TextOverflow.ellipsis,
                style: MdText.h2,
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _InfoLine(label: '设备 ID', value: formatID(p.id)),
            if (p.platform.isNotEmpty)
              _InfoLine(label: '系统平台', value: p.platform),
            if (p.hostname.isNotEmpty && p.hostname != mdDisplayName(p))
              _InfoLine(label: '主机名', value: p.hostname),
            _InfoLine(
              label: '当前状态',
              value: isSelf ? '本机在线' : (p.online ? '在线' : '离线'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: formatID(p.id)));
              showToast('已复制设备 ID');
            },
            child: const Text('复制 ID'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    final isSelf = p.id == MdDevices.instance.selfId;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: isSelf ? () => _showInfo(p, true) : widget.onOpen,
        onDoubleTap:
            !isSelf && p.online ? () => mdConnect(context, p.id) : null,
        child: Container(
          height: 60,
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: mdCard(color: _hover ? MdColors.cardHover : null),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: MdColors.accent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(mdPlatformIcon(p), size: 19, color: Colors.white),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        mdDisplayName(p),
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: MdColors.textPrimary,
                        ),
                      ),
                    ),
                    if (isSelf) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding:
                            const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: MdColors.accentSoft,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          '本机',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: MdColors.accent,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              _InfoIconButton(
                tooltip:
                    'ID ${formatID(p.id)}${isSelf ? ' · 本机' : (p.online ? ' · 在线' : ' · 离线')}',
                onTap: () => _showInfo(p, isSelf),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 18,
                child: isSelf
                    ? null
                    : const Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: MdColors.textTertiary,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoIconButton extends StatefulWidget {
  final String tooltip;
  final VoidCallback onTap;
  const _InfoIconButton({required this.tooltip, required this.onTap});

  @override
  State<_InfoIconButton> createState() => _InfoIconButtonState();
}

class _InfoIconButtonState extends State<_InfoIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 350),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: _hover ? MdColors.sidebarSelected : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(
              Icons.info_outline_rounded,
              size: 18,
              color: MdColors.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  final String label;
  final String value;
  const _InfoLine({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 72,
            child: Text(label, style: MdText.caption),
          ),
          Expanded(
            child: SelectableText(value, style: MdText.body),
          ),
        ],
      ),
    );
  }
}
