// "All devices": grouped list (computers / phones & tablets).
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../connect.dart';
import '../devices.dart';
import '../theme.dart';

class AllDevicesPage extends StatefulWidget {
  final List<Peer> peers;
  final ValueChanged<Peer> onOpen;
  final bool grouped;
  final String emptyHint;
  const AllDevicesPage({
    Key? key,
    required this.peers,
    required this.onOpen,
    this.grouped = true,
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

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    if (widget.grouped && !_tipClosed) {
      children.add(_Tip(onClose: () => setState(() => _tipClosed = true)));
      children.add(const SizedBox(height: 20));
    }
    if (widget.peers.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 40),
        child: Center(child: Text(widget.emptyHint, style: MdText.itemDim)),
      ));
    } else if (!widget.grouped) {
      children.addAll(widget.peers.map(_row));
    } else {
      for (final kind in MdDeviceKind.values) {
        final list = widget.peers.where((p) => mdKindOf(p) == kind).toList();
        if (list.isEmpty) continue;
        final open = _open[kind] ?? true;
        children.add(_GroupHeader(
          label: kind == MdDeviceKind.computer ? '电脑' : '手机/平板',
          count: list.length,
          open: open,
          onTap: () => setState(() => _open[kind] = !open),
        ));
        if (open) children.addAll(list.map(_row));
        children.add(const SizedBox(height: 14));
      }
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(40, 24, 40, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children),
        ),
      ),
    );
  }

  Widget _row(Peer p) => _DeviceRow(peer: p, onOpen: () => widget.onOpen(p));
}

class _Tip extends StatelessWidget {
  final VoidCallback onClose;
  const _Tip({required this.onClose});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
      decoration: mdCard(),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(Icons.info, size: 16, color: MdColors.accent),
          ),
          const SizedBox(width: 8),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('添加你的其他设备', style: MdText.section),
                SizedBox(height: 4),
                Text('在其他设备上安装 MyDesk 并登录同一账号，或者把设备加入收藏，就会出现在这里。',
                    style: MdText.caption),
              ],
            ),
          ),
          IconButton(
            splashRadius: 14,
            iconSize: 16,
            onPressed: onClose,
            icon: const Icon(Icons.close, color: MdColors.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  final String label;
  final int count;
  final bool open;
  final VoidCallback onTap;
  const _GroupHeader(
      {required this.label,
      required this.count,
      required this.open,
      required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(open ? Icons.expand_more : Icons.chevron_right,
                size: 18, color: MdColors.textSecondary),
            const SizedBox(width: 4),
            Text(label, style: MdText.section),
            const SizedBox(width: 6),
            Text('$count', style: MdText.caption),
          ],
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

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    final isSelf = p.id == bind_selfId();
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onOpen,
        onDoubleTap: p.online ? () => mdConnect(context, p.id) : null,
        child: Container(
          height: 54,
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: mdCard(color: _hover ? MdColors.sidebarBg : null),
          child: Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: p.online ? MdColors.accent : MdColors.textTertiary,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Icon(mdPlatformIcon(p), size: 17, color: Colors.white),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(mdDisplayName(p),
                    overflow: TextOverflow.ellipsis, style: MdText.item),
              ),
              if (isSelf) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: MdColors.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(3),
                  ),
                  child: const Text('本机',
                      style: TextStyle(fontSize: 11, color: MdColors.accent)),
                ),
              ],
              const Spacer(),
              Tooltip(
                message: 'ID ${formatID(p.id)}${p.online ? ' · 在线' : ' · 离线'}',
                child: const Icon(Icons.info_outline,
                    size: 18, color: MdColors.textSecondary),
              ),
              const SizedBox(width: 8),
              const Icon(Icons.chevron_right,
                  size: 18, color: MdColors.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

// ignore: non_constant_identifier_names
String bind_selfId() {
  try {
    return gFFI.serverModel.serverId.text.replaceAll(' ', '');
  } catch (_) {
    return '';
  }
}
