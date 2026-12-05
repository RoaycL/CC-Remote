import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../home.dart';
import '../theme.dart';
import '../i18n/i18n.dart';
import '../remote_sessions/remote_sessions.dart';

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
  void initState() {
    super.initState();
    MdRemoteSessions.instance.addListener(_onSessions);
    MdRemoteSessions.instance.watch();
  }

  void _onSessions() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    MdRemoteSessions.instance.removeListener(_onSessions);
    MdRemoteSessions.instance.unwatch();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final devices = MdDevices.instance.sidebar;
    final s = widget.state;
    final list = ListView(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 16),
      children: [
        _SectionHeader(
          icon: Icons.devices_other_outlined,
          label: tr('我的设备'),
          open: _devicesOpen,
          onTap: () => setState(() => _devicesOpen = !_devicesOpen),
        ),
        if (_devicesOpen) ...[
          for (final p in devices.take(_maxSidebarDevices))
            _NavItem(
              leading: _DeviceIcon(peer: p),
              dot: p.online,
              label: mdDisplayName(p),
              offline: !p.online,
              selected: s.nav == MdNav.device && s.deviceId == p.id,
              badge: MdRemoteSessions.instance.countOf(p.id),
              onTap: () => widget.onNavigate(MdNavState(MdNav.device, p.id)),
            ),
          _NavItem(
            leading:
                const _TileIcon(icon: Icons.grid_view_rounded, multi: true),
            label: tr('全部设备'),
            selected: s.nav == MdNav.allDevices,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.allDevices)),
          ),
        ],
        const SizedBox(height: 12),
        _SectionHeader(
          icon: Icons.handshake_outlined,
          label: tr('远程协助'),
          open: _assistOpen,
          onTap: () => setState(() => _assistOpen = !_assistOpen),
        ),
        if (_assistOpen) ...[
          _NavItem(
            leading: const _TileIcon(icon: Icons.connect_without_contact),
            label: tr('开始协助'),
            selected: s.nav == MdNav.assist,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.assist)),
          ),
          _NavItem(
            leading: const _TileIcon(icon: Icons.bookmark_rounded),
            label: tr('收藏设备'),
            selected: s.nav == MdNav.favorites,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.favorites)),
          ),
        ],
      ],
    );
    // macOS keeps 设置 in the top-right ≡ menu; Windows/Linux pin it to the
    // bottom of the sidebar like UU.
    if (Platform.isMacOS) return list;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: list),
        Container(height: 1, color: MdColors.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
          child: _NavItem(
            leading: const Icon(Icons.settings_outlined,
                size: 18, color: MdColors.textSecondary),
            label: tr('设置'),
            selected: s.nav == MdNav.settings,
            onTap: () => widget.onNavigate(const MdNavState(MdNav.settings)),
          ),
        ),
      ],
    );
  }
}

class _SectionHeader extends StatefulWidget {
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
  State<_SectionHeader> createState() => _SectionHeaderState();
}

class _SectionHeaderState extends State<_SectionHeader> {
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
          height: 34,
          margin: const EdgeInsets.only(bottom: 2),
          decoration: BoxDecoration(
            color: _hover ? MdColors.sidebarHover : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              const SizedBox(width: 8),
              Icon(widget.icon, size: 16, color: MdColors.textPrimary),
              const SizedBox(width: 8),
              Expanded(child: Text(widget.label, style: MdText.section)),
              Icon(
                widget.open
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.keyboard_arrow_down_rounded,
                size: 16,
                color: MdColors.textSecondary,
              ),
              const SizedBox(width: 6),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatefulWidget {
  final Widget leading;
  final String label;
  final bool selected;
  final bool offline;
  final bool? dot;
  final int badge;
  final VoidCallback onTap;
  const _NavItem({
    required this.leading,
    required this.label,
    required this.selected,
    required this.onTap,
    this.offline = false,
    this.dot,
    this.badge = 0,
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
          margin: const EdgeInsets.symmetric(vertical: 1.5),
          padding: const EdgeInsets.only(right: 8),
          decoration:
              BoxDecoration(color: bg, borderRadius: BorderRadius.circular(8)),
          child: Row(
            children: [
              SizedBox(
                width: 20,
                child: widget.dot == true
                    ? const Center(
                        child: CircleAvatar(
                            radius: 4, backgroundColor: MdColors.online))
                    : null,
              ),
              widget.leading,
              const SizedBox(width: 10),
              Expanded(
                child: Text(widget.label,
                    overflow: TextOverflow.ellipsis,
                    style: widget.offline ? MdText.itemOffline : MdText.item),
              ),
              if (widget.badge > 0) _ControlledBadge(count: widget.badge),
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
  const _TileIcon({required this.icon, this.multi = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      // UU: 20 px platform icons.
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: multi ? null : MdColors.accent,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Icon(icon,
          size: multi ? 19 : 13, color: multi ? MdColors.accent : Colors.white),
    );
  }
}

class _DeviceIcon extends StatelessWidget {
  final Peer peer;
  const _DeviceIcon({required this.peer});

  @override
  Widget build(BuildContext context) {
    return Container(
      // UU: 20 px platform icons.
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: peer.online ? MdColors.accent : MdColors.offlineTile,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Icon(mdPlatformIcon(peer), size: 13, color: Colors.white),
    );
  }
}

/// 「被控中」 count next to a device that someone is controlling right now.
class _ControlledBadge extends StatelessWidget {
  final int count;
  const _ControlledBadge({required this.count});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tr('{0} 个远程连接', [count]),
      waitDuration: const Duration(milliseconds: 400),
      child: Container(
        height: 18,
        padding: const EdgeInsets.symmetric(horizontal: 5),
        decoration: BoxDecoration(
          color: MdColors.accentSoft,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.screen_share_outlined,
                size: 11, color: MdColors.accent),
            const SizedBox(width: 3),
            Text('$count',
                style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: MdColors.accent)),
          ],
        ),
      ),
    );
  }
}
