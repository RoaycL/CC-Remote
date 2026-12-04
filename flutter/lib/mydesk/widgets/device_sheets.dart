// Device dialogs: 更多工具 (with 调整顺序), 设备信息, rename, delete and wake.
// Logic lives in devices/device_actions.dart; this file is presentation.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../devices.dart';
import '../devices/device_actions.dart';
import '../devices/device_groups.dart';
import '../theme.dart';
import '../wake/wake_model.dart';
import 'md_dialog.dart';
import 'incoming_banner.dart' show MdIncomingState;
import '../i18n/i18n.dart';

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
      MdTool.wakeOnLan => Icons.power_settings_new_rounded,
      MdTool.createShortcut => Icons.add_to_home_screen_outlined,
    };

String mdToolLabel(MdTool t) =>
    _actions.allTools.firstWhere((i) => i.tool == t).label;

// ------------------------------------------------------------ actions

Future<void> mdRenamePeer(BuildContext context, Peer p) async {
  final current = await _actions.currentAlias(p);
  if (!context.mounted) return;
  final fallback = p.hostname.isNotEmpty ? p.hostname : formatID(p.id);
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
bool mdCanWake(Peer p) =>
    !p.online && (_actions.canWake(p) || MdWake.instance.hasNetworkInfo(p.id));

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
    showToast(p.online ? tr('设备已在线') : tr('需要同一局域网，或在设备所在局域网开启唤醒代理'));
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

Future<void> showMdDeviceInfo(BuildContext context, Peer p) {
  return showMdDialog<void>(
    context,
    builder: (ctx) => AnimatedBuilder(
      animation:
          Listenable.merge([MdDevices.instance, MdIncomingState.instance]),
      builder: (ctx, _) {
        final peer = MdDevices.instance.byId(p.id) ?? p;
        final info = _actions.info(peer);
        final rows = <(String, String)>[
          (tr('设备 ID'), formatID(info.id)),
          if (info.hostname != null) (tr('主机名'), info.hostname!),
          if (info.username != null) (tr('用户名'), info.username!),
          if (info.platform != null) (tr('系统'), info.platform!),
          if (info.version != null) (tr('客户端版本'), info.version!),
          if (info.loginName != null) (tr('登录账号'), info.loginName!),
          if (info.deviceGroupName != null) (tr('设备分组'), info.deviceGroupName!),
          if (info.tags.isNotEmpty) (tr('标签'), info.tags.join(tr('、'))),
          if (info.forceAlwaysRelay) (tr('连接方式'), tr('始终通过中继')),
          if (info.note != null) (tr('备注'), info.note!),
        ];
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
                    trailing: info.isSelf
                        ? _Tag(tr('本机'))
                        : MdButton(
                            label: tr('重命名'),
                            kind: MdButtonKind.plain,
                            onTap: () => mdRenamePeer(ctx, peer)),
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
                      trailing: k == tr('设备 ID')
                          ? _IconBtn(
                              icon: Icons.copy_rounded,
                              tooltip: tr('复制'),
                              onTap: () => mdCopyPeerId(peer))
                          : null,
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

Future<void> showMdMoreTools(BuildContext context, Peer p) {
  return showMdDialog<void>(context, builder: (_) => _MoreTools(peer: p));
}

class _MoreTools extends StatefulWidget {
  final Peer peer;
  const _MoreTools({required this.peer});

  @override
  State<_MoreTools> createState() => _MoreToolsState();
}

class _MoreToolsState extends State<_MoreTools> {
  bool _editing = false;
  late List<MdTool> _order;
  late Set<MdTool> _pinned;

  List<MdTool> get _supported => [
        for (final i in _actions.allTools)
          if (_actions.isSupported(widget.peer, i.tool) ||
              i.tool == MdTool.wakeOnLan)
            i.tool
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
    final p = MdDevices.instance.byId(widget.peer.id) ?? widget.peer;
    final pinned = _actions.pinned;
    return SingleChildScrollView(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final t in _supported) ...[
          _ToolRow(
            tool: t,
            pinned: pinned.contains(t),
            enabled:
                t == MdTool.wakeOnLan ? mdCanWake(p) : _actions.isEnabled(p, t),
            disabledHint: t == MdTool.wakeOnLan
                ? (p.online ? tr('设备已在线') : tr('无可用唤醒方式'))
                : tr('设备离线'),
            onTap: () {
              Navigator.of(context).pop();
              if (t == MdTool.wakeOnLan) {
                mdWakePeer(context, p);
              } else {
                _actions.run(context, p, t);
              }
            },
          ),
          const SizedBox(height: 6),
        ],
      ]),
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
                    Icon(mdToolIcon(t),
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
            Icon(mdToolIcon(widget.tool), size: 18, color: fg),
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
              const Icon(Icons.chevron_right_rounded,
                  size: 18, color: MdColors.textTertiary),
          ]),
        ),
      ),
    );
  }
}
