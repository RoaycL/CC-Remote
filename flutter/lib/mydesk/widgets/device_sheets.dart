// Device dialogs: 更多工具 (with 调整顺序), 设备信息, rename, delete and wake.
// Logic lives in devices/device_actions.dart; this file is presentation.
import 'package:flutter/material.dart';

import 'open_icon.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../devices/device_actions.dart';
import '../devices/device_groups.dart';
import '../devices/device_info_sync.dart';
import '../theme.dart';
import '../wake/wake_model.dart';
import 'md_dialog.dart';
import 'incoming_banner.dart' show MdIncomingState;
import '../i18n/i18n.dart';
import '../native/md_sheet.dart';

MdDeviceActions get _actions => MdDeviceActions.instance;

IconData mdToolIcon(MdTool t) => switch (t) {
      MdTool.fileTransfer => Icons.drive_folder_upload_outlined,
      MdTool.viewOnly => Icons.ondemand_video_outlined,
      MdTool.terminal => Icons.terminal_outlined,
      MdTool.portForward => Icons.swap_horiz_rounded,
      MdTool.viewCamera => Icons.videocam_outlined,
      MdTool.terminalAdmin => Icons.admin_panel_settings_outlined,
      MdTool.rdp => Icons.desktop_windows_outlined,
      MdTool.requestApproval => Icons.how_to_reg_outlined,
      MdTool.wakeOnLan => Icons.settings_power_rounded,
      MdTool.createShortcut => Icons.add_to_home_screen_outlined,
      MdTool.restart => Icons.restart_alt_rounded,
      MdTool.shutdown => Icons.power_settings_new_rounded,
    };

String mdToolLabel(MdTool t) =>
    _actions.allTools.firstWhere((i) => i.tool == t).label;

// ------------------------------------------------------------ actions

Future<void> mdRenamePeer(BuildContext context, Peer p) async {
  final current = await _actions.currentAlias(p);
  if (!context.mounted) return;
  final fallback = p.hostname.isNotEmpty ? p.hostname : tr('远程设备');
  final res = await showMdTextInput(
    context,
    title: tr('重命名'),
    initial: current,
    hint: fallback,
    helper: tr('留空则显示设备原名称「{0}」', [fallback]),
  );
  if (res == null || res == current) return;
  await _actions.setAlias(p, res);
  showToast(res.isEmpty ? tr('已恢复原名称') : tr('已重命名'));
}

/// Returns true when the device was removed.
Future<bool> mdDeletePeer(BuildContext context, Peer p) async {
  if (isThisDevice(p)) {
    showToast(tr('不能删除本机'));
    return false;
  }
  final ok = await showMdConfirm(
    context,
    title: tr('删除设备'),
    message:
        tr('将「{0}」从设备列表、收藏和地址簿中移除。\n之后仍可通过设备 ID 重新连接。', [mdDisplayName(p)]),
    confirmLabel: tr('删除'),
    destructive: true,
  );
  if (!ok) return false;
  final removed = await _actions.delete(p);
  if (!removed) {
    showToast(tr('这台设备来自你的账号设备列表，需在账号后台移除'));
  } else {
    showToast(tr('已删除'));
  }
  return removed;
}

/// Remote power-on is possible directly (same LAN, MAC known) or through a
/// wake agent on the target's LAN (server knows the target's network).
/// Only Windows/Linux peers (UU hides it for Mac and phones).
bool mdCanWake(Peer p) =>
    !isThisDevice(p) &&
    (mdWakeAvailable(p) ||
        (_actions.isSupported(p, MdTool.wakeOnLan) &&
            !mdPeerOnline(p) &&
            MdWake.instance.hasNetworkInfo(p.id)));

/// Listen to this to keep tool enabled/disabled states current.
Listenable get mdToolStateListenable => Listenable.merge([
      _actions,
      MdDevices.instance,
      MdWake.instance,
      MdIncomingState.instance,
    ]);

/// Whether [t] is shown at all for [p] (unsupported tools are hidden, like UU).
bool mdToolVisible(Peer p, MdTool t) => _actions.isSupported(p, t);

bool mdToolEnabled(Peer p, MdTool t) => switch (t) {
      MdTool.wakeOnLan => mdCanWake(p),
      MdTool.restart ||
      MdTool.shutdown =>
        !isThisDevice(p) && _actions.isEnabled(p, t),
      _ => _actions.isEnabled(p, t),
    };

/// Short reason shown next to a disabled tool.
String mdToolDisabledHint(Peer p, MdTool t) {
  final online = mdPeerOnline(p);
  switch (t) {
    case MdTool.wakeOnLan:
      return online ? tr('设备已在线') : tr('未设置远程开机');
    case MdTool.restart:
    case MdTool.shutdown:
      if (isThisDevice(p)) return tr('本机');
      return online ? tr('暂不可用') : tr('设备离线');
    default:
      return online ? tr('暂不可用') : tr('设备离线');
  }
}

/// Runs a tool from the device page or 更多工具, with the confirmations and
/// feedback each one needs.
Future<void> mdRunTool(BuildContext context, Peer p, MdTool t) async {
  if (!mdToolEnabled(p, t)) {
    showToast(mdToolDisabledHint(p, t));
    return;
  }
  switch (t) {
    case MdTool.wakeOnLan:
      await mdWakePeer(context, p);
    case MdTool.restart:
      await mdPowerPeer(context, p, MdPowerAction.restart);
    case MdTool.shutdown:
      await mdPowerPeer(context, p, MdPowerAction.shutdown);
    default:
      await _actions.run(context, p, t);
  }
}

final Set<String> _powerPending = {};

Future<void> mdPowerPeer(
    BuildContext context, Peer p, MdPowerAction action) async {
  final restart = action == MdPowerAction.restart;
  final name = mdDisplayName(p);
  if (_powerPending.contains(p.id)) {
    showToast(tr('正在处理上一条指令…'));
    return;
  }
  final ok = await showMdConfirm(
    context,
    title: restart ? tr('重启「{0}」？', [name]) : tr('关闭「{0}」？', [name]),
    message: restart
        ? tr('设备会立即重启，正在进行的远程连接会断开，未保存的内容可能丢失。')
        : tr('设备会立即关机，未保存的内容可能丢失。之后需要在本地开机或通过远程开机才能再次连接。'),
    confirmLabel: restart ? tr('重启') : tr('关机'),
    destructive: true,
    nativeStyle: restart && (isMacOS || isWindows) ? 'device-restart' : null,
  );
  if (!ok) return;
  _powerPending.add(p.id);
  showToast(restart ? tr('正在发送重启指令…') : tr('正在发送关机指令…'));
  try {
    final r = await mdPowerAction(p, action);
    showToast(
      switch (r.status) {
        MdPowerStatus.sent => restart ? tr('设备正在重启') : tr('设备正在关机'),
        MdPowerStatus.queued => restart ? tr('已发送重启指令') : tr('已发送关机指令'),
        MdPowerStatus.deviceOffline => tr('设备离线'),
        MdPowerStatus.notAllowed => tr('对方关闭了「允许同账号设备远程重启/关机」'),
        MdPowerStatus.unsupportedPlatform => tr('这台设备不支持此操作'),
        MdPowerStatus.notLoggedIn => tr('登录已失效，请重新登录'),
        MdPowerStatus.rateLimited => tr('操作太频繁了，请稍等片刻再试'),
        MdPowerStatus.busy => tr('上一条指令还在执行，请稍候'),
        MdPowerStatus.expired ||
        MdPowerStatus.unconfirmed =>
          tr('设备没有响应，请稍后重试'),
        MdPowerStatus.executionFailed => tr('设备执行失败'),
        _ => tr('发送失败，请稍后重试'),
      },
      timeout: const Duration(seconds: 4),
    );
  } finally {
    _powerPending.remove(p.id);
  }
}

String mdWakeFailureText(MdWakeFailure? f) => switch (f) {
      MdWakeFailure.noAgent =>
        tr('这台设备所在的局域网里没有可用的唤醒代理。请在同一局域网内一台常开的设备上打开「作为唤醒代理」'),
      MdWakeFailure.noNetworkInfo => tr('还没有这台设备的网卡信息。请先让它开机并登录同一账号一次'),
      MdWakeFailure.agentOffline => tr('唤醒代理设备当前不在线'),
      MdWakeFailure.timeout => tr('已发送开机指令，但设备没有上线。请检查它的 BIOS 网络唤醒设置'),
      MdWakeFailure.notLoggedIn => tr('登录账号后才能通过唤醒代理远程开机'),
      MdWakeFailure.limitExceeded => tr('这个账号登记的局域网数量已达上限，请在不再使用的设备上关闭远程开机后重试'),
      MdWakeFailure.rateLimited ||
      MdWakeFailure.tooManyPolls =>
        tr('操作太频繁了，请稍等片刻再试'),
      _ => tr('网络异常，开机指令未能送达，请稍后重试'),
    };

Future<void> mdWakePeer(BuildContext context, Peer p) async {
  if (!mdCanWake(p)) {
    showToast(mdPeerOnline(p) ? tr('设备已在线') : tr('需要同一局域网，或在设备所在局域网开启唤醒代理'));
    return;
  }
  final wake = MdWake.instance;
  showToast(tr('正在发送开机指令…'));
  await wake.wake(p.id);
  switch (wake.stateOf(p.id)) {
    case MdWakeState.online:
      _actions.refresh(p);
      showToast(tr('{0} 已开机', [mdDisplayName(p)]));
      break;
    case MdWakeState.failed:
      showToast(mdWakeFailureText(wake.failureOf(p.id)),
          timeout: const Duration(seconds: 5));
      break;
    default:
      break;
  }
}

Future<void> mdCopyPeerId(Peer p) async {
  await Clipboard.setData(ClipboardData(text: formatID(p.id)));
  showToast(tr('已复制设备 ID'));
}

// ------------------------------------------------------------ 设备信息

/// 设备信息's rows after 名称 and 状态.
List<(String, String)> _deviceInfoRows(MdPeerInfo info) => [
      if (info.hostname != null) (tr('主机名'), info.hostname!),
      if (info.username != null) (tr('用户名'), info.username!),
      if (info.platform != null) (tr('系统'), info.platform!),
      if (info.osVersion != null) (tr('系统版本'), info.osVersion!),
      if (info.model != null) (tr('型号'), info.model!),
      if (info.board != null) (tr('主板'), info.board!),
      if (info.cpu != null) (tr('处理器'), info.cpu!),
      if (info.gpu != null) (tr('显卡'), info.gpu!),
      if (info.memory != null) (tr('内存'), info.memory!),
      if (info.nic != null) (tr('网卡'), info.nic!),
      if (info.version != null) (tr('客户端版本'), info.version!),
      if (info.loginName != null) (tr('登录账号'), info.loginName!),
      if (info.deviceGroupName != null) (tr('设备分组'), info.deviceGroupName!),
      if (info.tags.isNotEmpty) (tr('标签'), info.tags.join(tr('、'))),
      if (info.forceAlwaysRelay) (tr('连接方式'), tr('始终通过中继')),
      if (info.note != null) (tr('备注'), info.note!),
    ];

/// macOS: 设备信息 as a native sheet.
Map<String, Object?> _deviceInfoSheet(Peer p) {
  final peer = MdDevices.instance.byId(p.id) ?? p;
  final info = _actions.info(peer);
  return {
    'title': tr('设备信息'),
    'width': 400,
    'groups': [
      {
        'rows': [
          {
            't': 'info',
            'label': tr('名称'),
            'value': info.isSelf
                ? '${mdDisplayName(peer)} · ${tr('本机')}'
                : mdDisplayName(peer),
            'buttons': [
              {'id': 'rename', 'label': tr('重命名')}
            ],
          },
        ],
      },
      {
        'rows': [
          {
            't': 'info',
            'label': tr('状态'),
            'value': info.online ? tr('在线') : tr('离线'),
            if (info.online) 'color': 'online',
          },
          for (final (k, v) in _deviceInfoRows(info))
            {
              't': 'info',
              'label': k,
              'value': v,
            },
        ],
      },
    ],
    'buttons': [
      {'id': 'done', 'label': tr('完成'), 'primary': true},
    ],
  };
}

Future<void> showMdDeviceInfo(BuildContext context, Peer p) async {
  final native = await MdSheet.show(
    listen: [
      MdDevices.instance,
      MdIncomingState.instance,
      MdDeviceInfo.instance
    ],
    build: () => _deviceInfoSheet(p),
    onEvent: (sheet, id, _) async {
      final peer = MdDevices.instance.byId(p.id) ?? p;
      switch (id) {
        case 'done':
          sheet.close();
        case 'rename':
          if (context.mounted) await mdRenamePeer(context, peer);
        case 'copy':
          await mdCopyPeerId(peer);
      }
    },
  );
  if (native || !context.mounted) return;
  return showMdDialog<void>(
    context,
    builder: (ctx) => AnimatedBuilder(
      animation: Listenable.merge([
        MdDevices.instance,
        MdIncomingState.instance,
        MdDeviceInfo.instance
      ]),
      builder: (ctx, _) {
        final peer = MdDevices.instance.byId(p.id) ?? p;
        final info = _actions.info(peer);
        final rows = _deviceInfoRows(info);
        return MdDialogFrame(
          title: tr('设备信息'),
          width: 400,
          actions: [
            MdButton(
                label: tr('完成'),
                kind: MdButtonKind.primary,
                onTap: () => Navigator.of(ctx).pop()),
          ],
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                _InfoCard(children: [
                  _InfoRow(
                    label: tr('名称'),
                    value: mdDisplayName(peer),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (info.isSelf) ...[
                        _Tag(tr('本机')),
                        const SizedBox(width: 8),
                      ],
                      MdButton(
                          label: tr('重命名'),
                          kind: MdButtonKind.plain,
                          onTap: () => mdRenamePeer(ctx, peer)),
                    ]),
                  ),
                ]),
                const SizedBox(height: 10),
                _InfoCard(children: [
                  _InfoRow(
                    label: tr('状态'),
                    value: info.online ? tr('在线') : tr('离线'),
                    valueColor: info.online ? MdColors.online : null,
                  ),
                  for (final (k, v) in rows)
                    _InfoRow(
                      label: k,
                      value: v,
                    ),
                ]),
              ],
            ),
          ),
        );
      },
    ),
  );
}

class _InfoCard extends StatelessWidget {
  final List<Widget> children;
  const _InfoCard({required this.children});

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: Colors.white.mdAlpha(0.85),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.black.mdAlpha(0.06)),
        ),
        child: Column(children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Container(
                  margin: const EdgeInsets.only(left: 14),
                  height: 0.6,
                  color: Colors.black.mdAlpha(0.07)),
            children[i],
          ],
        ]),
      );
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;
  final Widget? trailing;
  const _InfoRow(
      {required this.label,
      required this.value,
      this.valueColor,
      this.trailing});

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 42),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
          child: Row(children: [
            SizedBox(
              width: 84,
              child: Text(label,
                  style: const TextStyle(
                      fontSize: 13, color: MdColors.textSecondary)),
            ),
            Expanded(
              child: SelectableText(value,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                      fontSize: 13, color: valueColor ?? MdColors.textPrimary)),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ]),
        ),
      );
}

class _Tag extends StatelessWidget {
  final String text;
  const _Tag(this.text);

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: MdColors.accentSoft,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(text,
            style: const TextStyle(fontSize: 11, color: MdColors.accent)),
      );
}

class _IconBtn extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _IconBtn(
      {required this.icon, required this.tooltip, required this.onTap});

  @override
  State<_IconBtn> createState() => _IconBtnState();
}

class _IconBtnState extends State<_IconBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            onTap: widget.onTap,
            child: Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: _hover ? Colors.black.mdAlpha(0.06) : null,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(widget.icon, size: 14, color: MdColors.textSecondary),
            ),
          ),
        ),
      );
}

// ------------------------------------------------------------ 更多工具

/// [edit] opens straight in 调整顺序 (the macOS native 更多工具 menu's last
/// item).
Future<void> showMdMoreTools(BuildContext context, Peer p,
    {bool edit = false}) async {
  if (edit && await _nativeToolOrder(p)) return;
  if (!context.mounted) return;
  return showMdDialog<void>(context,
      builder: (_) => _MoreTools(peer: p, edit: edit));
}

/// macOS: 调整顺序 as a native sheet; a switch per tool (shown in the
/// toolbar) with move up / down buttons. False when sheets are unavailable.
Future<bool> _nativeToolOrder(Peer p) {
  final supported = [
    for (final i in _actions.allTools)
      if (mdToolVisible(p, i.tool)) i.tool
  ];
  final pinnedNow = _actions.pinned;
  final pinned = pinnedNow.where(supported.contains).toSet();
  final order = [
    ...pinnedNow.where(supported.contains),
    ...supported.where((t) => !pinnedNow.contains(t)),
  ];
  const max = MdDeviceActions.maxPinnedTools;
  return MdSheet.show(
    build: () => {
      'title': tr('调整顺序'),
      'message': tr('打开的工具（最多 {0} 个）会按顺序显示在设备页的工具栏。', [max]),
      'width': 400,
      'maxHeight': 420,
      'groups': [
        {
          'rows': [
            for (final (i, t) in order.indexed)
              {
                't': 'toggle',
                'id': 'pin:${t.name}',
                'title': mdToolLabel(t),
                'value': pinned.contains(t),
                'enabled': pinned.contains(t) || pinned.length < max,
                'buttons': [
                  {
                    'id': 'up:${t.name}',
                    'symbol': 'chevron.up',
                    'label': tr('上移'),
                    'enabled': i > 0,
                  },
                  {
                    'id': 'down:${t.name}',
                    'symbol': 'chevron.down',
                    'label': tr('下移'),
                    'enabled': i < order.length - 1,
                  },
                ],
              },
          ],
        },
      ],
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
        {'id': 'done', 'label': tr('完成'), 'primary': true},
      ],
    },
    onEvent: (sheet, id, value) async {
      // Ids carry the tool, not its row, so a click queued before a redraw
      // still acts on the tool the user saw.
      final parts = id.split(':');
      final hit =
          parts.length == 2 ? order.indexWhere((t) => t.name == parts[1]) : -1;
      final i = hit < 0 ? null : hit;
      switch (parts.first) {
        case 'cancel':
          return sheet.close();
        case 'done':
          await _actions.setPinned(order.where(pinned.contains).toList());
          return sheet.close();
        case 'pin' when i != null && i < order.length:
          if (value == true && pinned.length < max) {
            pinned.add(order[i]);
          } else if (value != true) {
            pinned.remove(order[i]);
          }
        case 'up' when i != null && i > 0 && i < order.length:
          order.insert(i - 1, order.removeAt(i));
        case 'down' when i != null && i + 1 < order.length:
          order.insert(i + 1, order.removeAt(i));
      }
      sheet.refresh();
    },
  );
}

class _MoreTools extends StatefulWidget {
  final Peer peer;
  final bool edit;
  const _MoreTools({required this.peer, this.edit = false});

  @override
  State<_MoreTools> createState() => _MoreToolsState();
}

class _MoreToolsState extends State<_MoreTools> {
  bool _editing = false;
  late List<MdTool> _order;
  late Set<MdTool> _pinned;

  @override
  void initState() {
    super.initState();
    if (widget.edit) _startEdit();
  }

  List<MdTool> get _supported => [
        for (final i in _actions.allTools)
          if (mdToolVisible(widget.peer, i.tool)) i.tool
      ];

  void _startEdit() {
    final pinned = _actions.pinned;
    _pinned = pinned.toSet();
    _order = [
      ...pinned.where(_supported.contains),
      ..._supported.where((t) => !pinned.contains(t)),
    ];
    setState(() => _editing = true);
  }

  Future<void> _save() async {
    await _actions.setPinned(_order.where(_pinned.contains).toList());
    if (mounted) setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    return MdDialogFrame(
      title: _editing ? tr('调整顺序') : tr('更多工具'),
      width: 380,
      leadingAction:
          _editing ? null : MdButton(label: tr('调整顺序'), onTap: _startEdit),
      actions: _editing
          ? [
              MdButton(
                  label: tr('取消'),
                  onTap: () => setState(() => _editing = false)),
              MdButton(
                  label: tr('完成'), kind: MdButtonKind.primary, onTap: _save),
            ]
          : [
              MdButton(
                  label: tr('关闭'), onTap: () => Navigator.of(context).pop())
            ],
      child: AnimatedSize(
        duration: const Duration(milliseconds: 160),
        alignment: Alignment.topCenter,
        child: _editing ? _editList() : _toolList(),
      ),
    );
  }

  Widget _toolList() {
    return AnimatedBuilder(
      animation: mdToolStateListenable,
      builder: (context, _) {
        final p = MdDevices.instance.byId(widget.peer.id) ?? widget.peer;
        final pinned = _actions.pinned;
        // Same order as the device page: pinned first, then the rest.
        final tools = [
          ...pinned.where(_supported.contains),
          ..._supported.where((t) => !pinned.contains(t)),
        ];
        return SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final t in tools) ...[
              _ToolRow(
                tool: t,
                pinned: pinned.contains(t),
                enabled: mdToolEnabled(p, t),
                disabledHint: mdToolDisabledHint(p, t),
                onTap: () {
                  Navigator.of(context).pop();
                  mdRunTool(context, p, t);
                },
              ),
              const SizedBox(height: 6),
            ],
          ]),
        );
      },
    );
  }

  Widget _editList() {
    final full = _pinned.length >= MdDeviceActions.maxPinnedTools;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
            tr('勾选的工具（最多 {0} 个）会显示在设备页的工具栏，拖动调整顺序。',
                [MdDeviceActions.maxPinnedTools]),
            style: const TextStyle(
                fontSize: 12, height: 1.4, color: MdColors.textSecondary)),
        const SizedBox(height: 10),
        Flexible(
          child: ReorderableListView.builder(
            shrinkWrap: true,
            buildDefaultDragHandles: false,
            itemCount: _order.length,
            proxyDecorator: (child, _, __) => Material(
              color: Colors.transparent,
              elevation: 4,
              shadowColor: Colors.black.mdAlpha(0.2),
              borderRadius: BorderRadius.circular(8),
              child: child,
            ),
            // onReorderItem is 3.41+; CI still builds with Flutter 3.24.
            // ignore: deprecated_member_use
            onReorder: (from, to) => setState(() {
              if (to > from) to -= 1;
              _order.insert(to, _order.removeAt(from));
            }),
            itemBuilder: (_, i) {
              final t = _order[i];
              final on = _pinned.contains(t);
              return Padding(
                key: ValueKey(t),
                padding: const EdgeInsets.only(bottom: 6),
                child: Container(
                  height: 44,
                  padding: const EdgeInsets.only(left: 4, right: 6),
                  decoration: BoxDecoration(
                    color: on
                        ? MdColors.accent.mdAlpha(0.07)
                        : Colors.black.mdAlpha(0.03),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(children: [
                    Checkbox(
                      value: on,
                      activeColor: MdColors.accent,
                      visualDensity: VisualDensity.compact,
                      onChanged: (v) => setState(() {
                        if (v == true && !full) {
                          _pinned.add(t);
                        } else if (v == false) {
                          _pinned.remove(t);
                        }
                      }),
                    ),
                    MdOpenIcon(mdToolIcon(t),
                        size: 17,
                        color: on || !full
                            ? MdColors.textPrimary
                            : MdColors.actionDisabled),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(mdToolLabel(t),
                          style: TextStyle(
                              fontSize: 13.5,
                              color: on || !full
                                  ? MdColors.textPrimary
                                  : MdColors.actionDisabled)),
                    ),
                    ReorderableDragStartListener(
                      index: i,
                      child: const MouseRegion(
                        cursor: SystemMouseCursors.grab,
                        child: Padding(
                          padding: EdgeInsets.all(6),
                          child: Icon(Icons.drag_indicator_rounded,
                              size: 18, color: MdColors.textTertiary),
                        ),
                      ),
                    ),
                  ]),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ToolRow extends StatefulWidget {
  final MdTool tool;
  final bool pinned;
  final bool enabled;
  final String disabledHint;
  final VoidCallback onTap;
  const _ToolRow(
      {required this.tool,
      required this.pinned,
      required this.enabled,
      required this.disabledHint,
      required this.onTap});

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final on = widget.enabled;
    final base = widget.pinned ? 0.055 : 0.028;
    final fg = on ? MdColors.textPrimary : MdColors.actionDisabled;
    return MouseRegion(
      cursor: on ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: on ? widget.onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          height: 46,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: Colors.black.mdAlpha(on && _hover ? base + 0.035 : base),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(children: [
            MdOpenIcon(mdToolIcon(widget.tool), size: 18, color: fg),
            const SizedBox(width: 12),
            Expanded(
              child: Text(mdToolLabel(widget.tool),
                  style: TextStyle(fontSize: 13.5, color: fg)),
            ),
            if (!on)
              Text(widget.disabledHint,
                  style: const TextStyle(
                      fontSize: 11.5, color: MdColors.textTertiary))
            else
              const MdOpenIcon(Icons.chevron_right_rounded,
                  size: 18, color: MdColors.textTertiary),
          ]),
        ),
      ),
    );
  }
}
