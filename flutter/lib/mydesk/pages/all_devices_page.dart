// "All devices": grouped list (computers / phones & tablets).
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show gFFI, isWindows, mainGetBoolOptionSync, translate;
import 'package:flutter_hbb/common/formatter/id_formatter.dart' show trimID;
import 'package:flutter_hbb/consts.dart' show kOptionStopService;
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/models/server_model.dart' show kUsePermanentPassword;

import '../connect.dart';
import '../devices/device_actions.dart' show MdTool;
import '../devices/device_groups.dart'
    show MdDeviceKind, MdDevicePrefs, isThisDevice, mdKindOf;
import '../widgets/device_sheets.dart';
import '../widgets/device_platform_badge.dart';
import '../devices.dart';
import '../theme.dart';
import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart' show mdNativeAlert;
import '../native/md_shell.dart' show MdShell, mdPlatformSymbol, mdRemoteBlocked;
import '../settings/settings_model.dart' show MdSettings;
import '../wake/wake_model.dart' show MdWake, MdWakeState;
import '../widgets/top_bar.dart' show mdPeerMenuItems, mdPeerMenuRun;
import 'assist_page.dart' show mdCopyLocalDevice;
import 'device_page_native.dart' show mdDeviceNativeEvent;

/// [peers] with this device first (added when missing).
List<Peer> mdPeersWithSelf(List<Peer> peers) {
  final selfId = MdDevices.instance.selfId;
  if (selfId.isEmpty) return peers;
  final existingIdx = peers.indexWhere((p) => p.id == selfId);
  if (existingIdx >= 0) {
    final list = List<Peer>.from(peers);
    final self = list.removeAt(existingIdx);
    list.insert(0, self);
    return list;
  }
  final self = MdDevices.instance.selfPeer();
  if (self == null) return peers;
  return [self, ...peers];
}

/// macOS: the page as native state (custom/macos/md_shell.swift
/// MdAllDevicesPage); clicks come back to [mdAllDevicesNativeEvent].
Map<String, Object> mdAllDevicesNative(List<Peer> all) {
  final prefs = MdDevicePrefs.instance;
  final peers = mdPeersWithSelf(all);
  final selfId = MdDevices.instance.selfId;
  final swiftUI = MdShell.swiftUIPages;
  final useLocalNames = swiftUI && !gFFI.userModel.isLogin;
  return {
    'kind': 'allDevices',
    if (swiftUI)
      'swiftUI': {
        'connect': tr('连接'),
        'online': tr('在线'),
        'offline': tr('离线'),
      },
    if (!prefs.addDeviceBannerDismissed)
      'tip': {
        'title': tr('添加你的其他设备'),
        'body':
            tr('在其他设备上安装 {0} 并登录同一账号，或将常用设备加入收藏，即可快速进行远程控制和文件传输。', [mdAppName]),
        'close': tr('关闭'),
      },
    'empty': {
      'title': tr('暂无设备'),
      'hint': tr('还没有设备。连接过的设备、收藏和地址簿里的设备会显示在这里。'),
    },
    'groups': [
      for (final kind in MdDeviceKind.values)
        if (peers.any((p) => mdKindOf(p) == kind))
          {
            'id': kind.name,
            'label': kind == MdDeviceKind.computer ? tr('电脑') : tr('手机/平板'),
            'count': peers.where((p) => mdKindOf(p) == kind).length,
            'open': !prefs.isGroupCollapsed(kind),
            'rows': [
              for (final p in peers.where((p) => mdKindOf(p) == kind))
                {
                  'id': p.id,
                  'name': mdDisplayName(p),
                  'symbol': mdPlatformSymbol(p),
                  'self': p.id == selfId,
                  'online': true, // UU 全部设备 shows no online state
                  if (p.id == selfId) 'tag': tr('本机'),
                  'canConnect': p.id != selfId && p.online,
                  if (swiftUI) ...{
                    'useLocalName': useLocalNames && p.id != selfId,
                    'menu': {
                      if (p.id != selfId && mdToolVisible(p, MdTool.fileTransfer))
                        'fileTransfer': mdToolLabel(MdTool.fileTransfer),
                      for (final item in mdPeerMenuItems(p))
                        if (item.value != null &&
                            (p.id != selfId || item.value != 'delete'))
                          item.value!: item.label,
                    },
                  },
                  'tooltip': tr('设备信息'),
                },
            ],
          },
    ],
  };
}

bool _deviceGridWaking(String id) => switch (MdWake.instance.stateOf(id)) {
      MdWakeState.sending || MdWakeState.sent || MdWakeState.waitingOnline =>
        true,
      _ => false,
    };

Map<String, Map<String, bool>> mdDeviceGridWakes() {
  final wakes = <String, Map<String, bool>>{};
  for (final peer in MdDevices.instance.all) {
    final canWake = mdCanWake(peer);
    final waking = _deviceGridWaking(peer.id);
    if (canWake || waking) {
      wakes[peer.id] = {'canWake': canWake, 'waking': waking};
    }
  }
  return wakes;
}

final _nonTemporaryCodeCharacter = RegExp(r'[^0-9a-z]');

Map<String, Object> mdDeviceGridLocal() {
  final model = gFFI.serverModel;
  final id = model.serverId.text == translate('Generating ...')
      ? ''
      : MdDevices.instance.selfId;
  final verificationMethod = model.verificationMethod;
  final code = model.serverPasswd.text;
  return {
    'id': id,
    'verificationMethod': verificationMethod,
    'hasTemporaryCode': id.isNotEmpty &&
        verificationMethod != kUsePermanentPassword &&
        model.approveMode != 'click' &&
        !bind.isOutgoingOnly() &&
        !mainGetBoolOptionSync(kOptionStopService) &&
        MdSettings.instance.tempPasswordLengths.contains(code.length) &&
        !_nonTemporaryCodeCharacter.hasMatch(code),
  };
}

const _deviceGridTools = [
  MdTool.viewOnly,
  MdTool.terminal,
  MdTool.terminalAdmin,
  MdTool.portForward,
  MdTool.viewCamera,
  MdTool.restart,
  MdTool.shutdown,
];

bool _deviceGridToolEnabled(Peer peer, MdTool tool) {
  if (!mdToolEnabled(peer, tool)) return false;
  if (tool != MdTool.restart && tool != MdTool.shutdown) return true;
  final user = gFFI.userModel;
  return user.isLogin &&
      MdDevices.instance.accountPeer(peer.id)?.loginName == user.userName.value;
}

bool _deviceGridGroupOpen(Peer peer) =>
    !MdDevicePrefs.instance.isGroupCollapsed(mdKindOf(peer));

Map<String, List<String>> mdDeviceGridTools() => {
      for (final peer in MdDevices.instance.all)
        if (!isThisDevice(peer) && _deviceGridGroupOpen(peer))
          peer.id: [
            for (final tool in _deviceGridTools)
              if (_deviceGridToolEnabled(peer, tool)) tool.name,
          ],
    };

Future<void> mdDeviceGridEvent(
  BuildContext context,
  String? id,
  Object? event,
  bool Function() current, {
  Future<bool> Function(String, MdTool)? validateTool,
}) async {
  if (!current()) return;
  switch ((id, event)) {
    case ('shareLocalDevice', [String peerId, String action]):
      if (await mdRemoteBlocked() || !context.mounted || !current()) return;
      final local = mdDeviceGridLocal();
      if (peerId.isEmpty || trimID(peerId) != local['id']) return;
      final peer = MdDevices.instance.byId(peerId);
      if (peer == null || !_deviceGridGroupOpen(peer)) return;
      if (local['verificationMethod'] == kUsePermanentPassword) {
        if (action == 'copyId') mdCopyLocalDevice(withCode: false);
      } else if (action == 'share' && local['hasTemporaryCode'] == true) {
        mdCopyLocalDevice(withCode: true);
      }
    case ('deviceGridTool', [String peerId, String name]):
      final tool = _deviceGridTools.where((t) => t.name == name).firstOrNull;
      if (tool == null) return;
      Peer? target() {
        final peer = MdDevices.instance.byId(peerId);
        return peer != null &&
                !isThisDevice(peer) &&
                _deviceGridGroupOpen(peer) &&
                _deviceGridToolEnabled(peer, tool)
            ? peer
            : null;
      }

      if (validateTool != null &&
          (target() == null || !await validateTool(peerId, tool))) {
        return;
      }
      if (!context.mounted || !current()) return;
      final peer = target();
      if (peer != null) {
        await mdDeviceNativeEvent(
            context, peer, 'tool', tool.name, mdRemoteBlocked);
      }
  }
}

/// Runs a click on the native page.
void mdAllDevicesNativeEvent(BuildContext context, String? id, Object? value,
    ValueChanged<Peer> onOpen) {
  Peer? peer() {
    final peerId = value as String?;
    if (peerId == null) return null;
    if (peerId == MdDevices.instance.selfId) {
      return MdDevices.instance.byId(peerId) ?? MdDevices.instance.selfPeer();
    }
    return MdDevices.instance.byId(peerId);
  }

  switch (id) {
    case 'tip':
      MdDevicePrefs.instance.setAddDeviceBannerDismissed(true);
    case 'group':
      final kind = MdDeviceKind.values.where((k) => k.name == value);
      if (kind.isNotEmpty) {
        MdDevicePrefs.instance.toggleGroupCollapsed(kind.first);
      }
    case 'open':
      final p = peer();
      if (p != null) onOpen(p);
    case 'info':
      final p = peer();
      if (p != null) showMdDeviceInfo(context, p);
    case 'connect':
      final p = peer();
      if (p != null && p.online) mdConnect(context, p.id);
    case 'wakeDevice'
        when (MdShell.swiftUIPages || isWindows) && value is String:
      final p = MdDevices.instance.byId(value);
      if (p != null && mdCanWake(p) && !_deviceGridWaking(p.id)) {
        mdWakePeer(context, p);
      }
    case 'menu' when MdShell.swiftUIPages:
      if (value case [String peerId, String action]) {
        final p = MdDevices.instance.byId(peerId);
        if (p != null) _runNativeDeviceMenu(context, p, action);
      }
  }
}

Future<void> _runNativeDeviceMenu(
    BuildContext context, Peer peer, String action) async {
  try {
    if (action == 'fileTransfer') {
      await mdRunTool(context, peer, MdTool.fileTransfer);
    } else {
      await mdPeerMenuRun(context, peer, action, null);
    }
  } catch (error) {
    if (!context.mounted) return;
    await mdNativeAlert(
      title: tr('操作失败'),
      message: error.toString(),
      buttons: [tr('确定')],
      style: 'warning',
    );
  }
}

class AllDevicesPage extends StatefulWidget {
  final List<Peer> peers;
  final ValueChanged<Peer> onOpen;
  final bool grouped;
  final String? emptyHint;
  const AllDevicesPage({
    Key? key,
    required this.peers,
    required this.onOpen,
    this.grouped = true,
    this.emptyHint,
  }) : super(key: key);

  @override
  State<AllDevicesPage> createState() => _AllDevicesPageState();
}

class _AllDevicesPageState extends State<AllDevicesPage> {
  final _prefs = MdDevicePrefs.instance;

  @override
  void initState() {
    super.initState();
    _prefs.addListener(_onPrefs);
  }

  @override
  void dispose() {
    _prefs.removeListener(_onPrefs);
    super.dispose();
  }

  void _onPrefs() {
    if (mounted) setState(() {});
  }

  List<Peer> _peersWithSelf() =>
      widget.grouped ? mdPeersWithSelf(widget.peers) : widget.peers;

  @override
  Widget build(BuildContext context) {
    final peers = _peersWithSelf();
    final children = <Widget>[];
    if (widget.grouped && !_prefs.addDeviceBannerDismissed) {
      children
          .add(_Tip(onClose: () => _prefs.setAddDeviceBannerDismissed(true)));
      children.add(const SizedBox(height: 24));
    }
    if (peers.isEmpty) {
      children.add(_EmptyState(
        icon: widget.grouped
            ? Icons.devices_other_outlined
            : Icons.bookmark_border_rounded,
        title: widget.grouped ? tr('暂无设备') : tr('暂无收藏设备'),
        hint: widget.emptyHint ?? tr('还没有设备。连接过的设备、收藏和地址簿里的设备会显示在这里。'),
      ));
    } else if (!widget.grouped) {
      children.addAll(peers.map(_row));
    } else {
      for (final kind in MdDeviceKind.values) {
        final list = peers.where((p) => mdKindOf(p) == kind).toList();
        if (list.isEmpty) continue;
        final open = !_prefs.isGroupCollapsed(kind);
        children.add(_GroupHeader(
          label: kind == MdDeviceKind.computer ? tr('电脑') : tr('手机/平板'),
          count: list.length,
          open: open,
          onTap: () => _prefs.toggleGroupCollapsed(kind),
        ));
        if (open) {
          children.add(const SizedBox(height: 8));
          children.addAll(list.map(_row));
        }
        children.add(const SizedBox(height: 14));
      }
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
          MdSizes.pagePadding, 24, MdSizes.pagePadding, 28),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.listMaxWidth),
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
            child: Icon(Icons.info, size: 16, color: MdColors.accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('添加你的其他设备'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: MdColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  tr('在其他设备上安装 {0} 并登录同一账号，或将常用设备加入收藏，即可快速进行远程控制和文件传输。',
                      [mdAppName]),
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
                width: 30,
                height: 24,
                decoration: BoxDecoration(
                  color:
                      _closeHover ? MdColors.sidebarHover : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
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
                size: 20,
                color: MdColors.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                widget.label,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: MdColors.textPrimary,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${widget.count}',
                style: const TextStyle(
                  fontSize: 14,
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

  void _showInfo(Peer p, bool isSelf) => showMdDeviceInfo(context, p);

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
          // UU: 56-high cards every 64.
          height: 56,
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: mdCard(color: _hover ? MdColors.cardHover : null),
          child: Row(
            children: [
              MdDevicePlatformBadge(
                  peer: p, inList: true, local: isSelf, showStatus: false),
              const SizedBox(width: 8),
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
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: MdColors.accentSoft,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          tr('本机'),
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
                tooltip: tr('设备信息'),
                onTap: () => _showInfo(p, isSelf),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 26,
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
            // UU: 26×26 row buttons.
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: _hover ? MdColors.sidebarSelected : Colors.transparent,
              borderRadius: BorderRadius.circular(13),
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
