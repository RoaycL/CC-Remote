import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import 'open_icon.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../home.dart';
import '../theme.dart';
import '../windows_ui_font.dart';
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
      // UU (Windows): highlights run 3 from the left edge, 6 from the right.
      padding: MdWin.on
          ? const EdgeInsets.fromLTRB(3, 6, 6, 16)
          : const EdgeInsets.fromLTRB(10, 6, 10, 16),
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
        // UU (Windows): 设置 sits in the section-header column (18 px icon
        // 13 in, label 9 after it) below a full-width line, no chevron.
        Padding(
          padding: const EdgeInsets.fromLTRB(3, 10, 6, 8),
          child: _SectionHeader(
            icon: Icons.settings_outlined,
            label: tr('设置'),
            open: false,
            chevron: false,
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
  final bool chevron;
  final bool selected;
  const _SectionHeader(
      {required this.icon,
      required this.label,
      required this.open,
      required this.onTap,
      this.chevron = true,
      this.selected = false});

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
          // UU (Windows): 40 pitch, 18 px icon 13 in, label 9 after it.
          height: MdWin.on ? 36 : 34,
          margin: MdWin.on
              ? const EdgeInsets.symmetric(vertical: 2)
              : const EdgeInsets.only(bottom: 2),
          decoration: BoxDecoration(
            color: widget.selected
                ? (MdWin.on ? MdWin.selected : MdColors.sidebarSelected)
                : _hover
                    ? (MdWin.on ? MdWin.hover : MdColors.sidebarHover)
                    : Colors.transparent,
            borderRadius: BorderRadius.circular(MdWin.on ? 4 : 8),
          ),
          child: Row(
            children: [
              SizedBox(width: MdWin.on ? 13 : 8),
              MdOpenIcon(widget.icon,
                  size: MdWin.on ? 18 : 16, color: MdColors.textPrimary),
              SizedBox(width: MdWin.on ? 9 : 8),
              Expanded(
                child: Text(widget.label,
                    style: mdWindowsUiWeight(MdText.section)),
              ),
              if (widget.chevron)
                MdOpenIcon(
                  widget.open
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 16,
                  color: MdColors.textSecondary,
                ),
              SizedBox(width: MdWin.on ? 3 : 6),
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
    final win = MdWin.on;
    final bg = widget.selected
        ? (win ? MdWin.selected : MdColors.sidebarSelected)
        : (_hover
            ? (win ? MdWin.hover : MdColors.sidebarHover)
            : Colors.transparent);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          height: MdSizes.itemHeight,
          // UU (Windows): 40 pitch, 6 px dot centred 25 in, 20 px icon 38 in,
          // label 14 after it, 3×16 blue marker on the selected row.
          margin: EdgeInsets.symmetric(vertical: win ? 2 : 1.5),
          padding: const EdgeInsets.only(right: 8),
          decoration: BoxDecoration(
              color: bg, borderRadius: BorderRadius.circular(win ? 4 : 8)),
          child: Row(
            children: [
              SizedBox(
                width: win ? 38 : 20,
                child: Stack(alignment: Alignment.center, children: [
                  if (win && widget.selected)
                    Positioned(
                      left: 0,
                      child: Container(
                        width: 3,
                        height: 16,
                        decoration: BoxDecoration(
                          color: MdColors.accent,
                          borderRadius: BorderRadius.circular(1.5),
                        ),
                      ),
                    ),
                  if (widget.dot == true)
                    Positioned(
                      left: win ? 22 : 6,
                      child: CircleAvatar(
                          radius: win ? 3 : 4,
                          backgroundColor: MdColors.online),
                    ),
                ]),
              ),
              widget.leading,
              SizedBox(width: win ? 14 : 8),
              Expanded(
                child: Text(widget.label,
                    overflow: TextOverflow.ellipsis,
                    style: mdWindowsUiWeight(widget.offline
                        ? (win
                            ? MdText.item.copyWith(color: MdColors.textMuted)
                            : MdText.itemOffline)
                        : MdText.item)),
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
      child: MdOpenIcon(icon,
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
      child: MdOpenIcon(mdPlatformIcon(peer), size: 13, color: Colors.white),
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
        // UU (Windows): 26×16 outlined tag.
        height: MdWin.on ? 16 : 18,
        padding: EdgeInsets.symmetric(horizontal: MdWin.on ? 4 : 5),
        decoration: BoxDecoration(
          color: MdWin.on ? null : MdColors.accentSoft,
          border: MdWin.on ? Border.all(color: MdColors.accent) : null,
          borderRadius: BorderRadius.circular(MdWin.on ? 3 : 9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MdOpenIcon(Icons.screen_share_outlined,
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
