import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../home.dart';
import '../theme.dart';

class MdSidebar extends StatefulWidget {
  final MdNavState state;
  final ValueChanged<MdNavState> onNavigate;
  const MdSidebar({Key? key, required this.state, required this.onNavigate})
      : super(key: key);

  @override
  State<MdSidebar> createState() => _MdSidebarState();
}

class _MdSidebarState extends State<MdSidebar> {
  bool _devicesOpen = true;
  bool _assistOpen = true;
  static const _maxSidebarDevices = 8;

  @override
  Widget build(BuildContext context) {
    final devices = MdDevices.instance.sidebar;
    final s = widget.state;
    return ListView(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
      children: [
        _SectionHeader(
          icon: Icons.devices_other_outlined,
          label: '我的设备',
          open: _devicesOpen,
          onTap: () => setState(() => _devicesOpen = !_devicesOpen),
        ),
        if (_devicesOpen) ...[
          for (final p in devices.take(_maxSidebarDevices))
            _NavItem(
              leading: _DeviceIcon(peer: p),
              dot: p.online,
              label: mdDisplayName(p),
              dim: !p.online,
              selected: s.nav == MdNav.device && s.deviceId == p.id,
              onTap: () => widget.onNavigate(MdNavState(MdNav.device, p.id)),
            ),
          _NavItem(
            leading: const _TileIcon(icon: Icons.apps_rounded, multi: true),
            label: '全部设备',
            selected: s.nav == MdNav.allDevices,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.allDevices)),
          ),
        ],
        const SizedBox(height: 6),
        _SectionHeader(
          icon: Icons.handshake_outlined,
          label: '远程协助',
          open: _assistOpen,
          onTap: () => setState(() => _assistOpen = !_assistOpen),
        ),
        if (_assistOpen) ...[
          _NavItem(
            leading: const _TileIcon(icon: Icons.connect_without_contact),
            label: '开始协助',
            selected: s.nav == MdNav.assist,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.assist)),
          ),
          _NavItem(
            leading: const _TileIcon(icon: Icons.bookmark_rounded),
            label: '收藏设备',
            selected: s.nav == MdNav.favorites,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.favorites)),
          ),
        ],
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool open;
  final VoidCallback onTap;
  const _SectionHeader(
      {required this.icon,
      required this.label,
      required this.open,
      required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: SizedBox(
        height: 34,
        child: Row(
          children: [
            const SizedBox(width: 8),
            Icon(icon, size: 16, color: MdColors.textPrimary),
            const SizedBox(width: 8),
            Expanded(child: Text(label, style: MdText.section)),
            Icon(open ? Icons.expand_less : Icons.expand_more,
                size: 18, color: MdColors.textSecondary),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }
}

class _NavItem extends StatefulWidget {
  final Widget leading;
  final String label;
  final bool selected;
  final bool dim;
  final bool? dot;
  final VoidCallback onTap;
  const _NavItem({
    required this.leading,
    required this.label,
    required this.selected,
    required this.onTap,
    this.dim = false,
    this.dot,
  });

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.selected
        ? MdColors.sidebarSelected
        : (_hover ? MdColors.sidebarHover : Colors.transparent);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          height: MdSizes.itemHeight,
          margin: const EdgeInsets.symmetric(vertical: 1),
          decoration:
              BoxDecoration(color: bg, borderRadius: BorderRadius.circular(6)),
          child: Row(
            children: [
              SizedBox(
                width: 22,
                child: widget.dot == true
                    ? const Center(
                        child: CircleAvatar(
                            radius: 3, backgroundColor: MdColors.online))
                    : null,
              ),
              widget.leading,
              const SizedBox(width: 10),
              Expanded(
                child: Text(widget.label,
                    overflow: TextOverflow.ellipsis,
                    style: widget.dim ? MdText.itemDim : MdText.item),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small rounded blue tile with a white glyph.
class _TileIcon extends StatelessWidget {
  final IconData icon;
  final bool multi;
  final Color color;
  const _TileIcon({required this.icon, this.multi = false})
      : color = MdColors.accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: multi ? null : color,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Icon(icon, size: multi ? 20 : 14,
          color: multi ? color : Colors.white),
    );
  }
}

class _DeviceIcon extends StatelessWidget {
  final Peer peer;
  const _DeviceIcon({required this.peer});

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: peer.online ? 1 : 0.45,
      child: Container(
        width: 20,
        height: 20,
        decoration: BoxDecoration(
          color: peer.online ? MdColors.accent : MdColors.textTertiary,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Icon(mdPlatformIcon(peer), size: 13, color: Colors.white),
      ),
    );
  }
}
