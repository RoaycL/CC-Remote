import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

import '../devices.dart';
import '../pages/server_settings_page.dart';
import '../theme.dart';
import '../account/profile_ui.dart' show MdAccountAvatar;
import 'caption_button.dart' show MdWindowCaptions;
import 'popover.dart';
import 'device_sheets.dart';
import '../devices/device_actions.dart';
import '../devices/device_groups.dart' show isThisDevice;
import 'incoming_banner.dart' show MdIncomingState;
import '../remote/auto_unlock.dart' show mdHasSavedOsPassword;
import '../remote/auto_unlock_ui.dart';
import '../i18n/i18n.dart';

class MdTopBar extends StatelessWidget {
  final String title;
  final Peer? peer;
  final VoidCallback onAccount;
  final VoidCallback onSettings;
  final VoidCallback? onPeerRemoved;
  const MdTopBar({
    Key? key,
    required this.title,
    required this.onAccount,
    required this.onSettings,
    this.peer,
    this.onPeerRemoved,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final offline = peer != null && !peer!.online;
    return SizedBox(
      height: MdSizes.topBarHeight,
      child: Row(
        children: [
          const SizedBox(width: 36),
          if (peer != null) ...[
            AnimatedBuilder(
              animation: MdIncomingState.instance,
              builder: (_, __) => _StatusPill(online: mdPeerOnline(peer!)),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Row(
              children: [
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
            ),
          ),
          _ToolCluster(onAccount: onAccount, onSettings: onSettings),
          // Leave the top-right corner to the window caption buttons.
          SizedBox(
              width: MdWindowCaptions.shown ? MdWindowCaptions.width + 8 : 16),
        ],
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
            online ? tr('在线') : tr('离线'),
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
  bool _open = false;

  Future<void> _openMenu(BuildContext anchor) async {
    final p = widget.peer;
    final isFav = MdDevices.instance.isFavorite(p.id);
    setState(() => _open = true);
    final action = await showMdPopover<String>(
      anchor: anchor,
      alignLeft: true,
      width: 168,
      gap: 6,
      builder: (ctx) {
        void pick(String v) => Navigator.of(ctx).pop(v);
        return MdMenuSurface(
          children: [
            MdMenuItem(
              icon: Icons.refresh_rounded,
              label: tr('刷新'),
              onTap: () => pick('refresh'),
            ),
            MdMenuItem(
              icon: Icons.edit_outlined,
              label: tr('重命名'),
              onTap: () => pick('rename'),
            ),
            MdMenuItem(
              icon: Icons.info_outline_rounded,
              label: tr('设备信息'),
              onTap: () => pick('info'),
            ),
            if (!isThisDevice(p) && mdOsPasswordSupported(p.platform))
              MdMenuItem(
                icon: Icons.password_rounded,
                label:
                    mdHasSavedOsPassword(p.id) ? tr('锁屏密码（已保存）') : tr('锁屏密码…'),
                onTap: () => pick('os-password'),
              ),
            MdMenuItem(
              icon: isFav ? Icons.star_rounded : Icons.star_outline_rounded,
              label: isFav ? tr('取消收藏') : tr('收藏设备'),
              onTap: () => pick('fav'),
            ),
            MdMenuItem(
              icon: Icons.copy_rounded,
              label: tr('复制设备 ID'),
              onTap: () => pick('copy'),
            ),
            const MdMenuDivider(),
            MdMenuItem(
              icon: Icons.delete_outline_rounded,
              label: tr('删除设备'),
              color: const Color(0xFFE5484D),
              onTap: () => pick('delete'),
            ),
          ],
        );
      },
    );
    if (!mounted) return;
    setState(() => _open = false);
    switch (action) {
      case 'refresh':
        await MdDeviceActions.instance.refresh(p);
        showToast(tr('已刷新'));
        break;
      case 'rename':
        await mdRenamePeer(context, p);
        break;
      case 'info':
        await showMdDeviceInfo(context, p);
        break;
      case 'os-password':
        await mdEditOsPassword(context, p.id, mdDisplayName(p));
        break;
      case 'fav':
        final added = await MdDevices.instance.toggleFavorite(p.id);
        showToast(added ? tr('已加入收藏') : tr('已取消收藏'));
        break;
      case 'copy':
        await mdCopyPeerId(p);
        break;
      case 'delete':
        if (await mdDeletePeer(context, p)) widget.onRemoved?.call();
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = _hover || _open;
    return Builder(
      builder: (anchor) => Tooltip(
        message: tr('更多操作'),
        waitDuration: const Duration(milliseconds: 500),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            onTap: () => _openMenu(anchor),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 90),
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: active ? Colors.black.mdAlpha(0.06) : Colors.transparent,
                borderRadius: BorderRadius.circular(7),
              ),
              child: Icon(
                Icons.more_vert_rounded,
                size: 18,
                color: active ? MdColors.textPrimary : MdColors.textSecondary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Rounded "capsule" holding the global actions, top-right.
class _ToolCluster extends StatelessWidget {
  final VoidCallback onAccount;
  final VoidCallback onSettings;
  const _ToolCluster({required this.onAccount, required this.onSettings});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: BoxDecoration(
        color: MdColors.cardHover,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: MdColors.cardBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ToolButton(
            icon: Icons.refresh_rounded,
            tooltip: tr('刷新设备'),
            onTap: () => MdDevices.instance.refresh(),
          ),
          _AccountButton(onAccount: onAccount),
          MdSettingsMenu(onSettings: onSettings),
        ],
      ),
    );
  }
}

enum _AccountAction { account, logout }

class _AccountButton extends StatelessWidget {
  final VoidCallback onAccount;
  const _AccountButton({required this.onAccount});

  @override
  Widget build(BuildContext context) {
    if (bind.isDisableAccount()) return const SizedBox.shrink();
    return Obx(() {
      final user = gFFI.userModel;
      final username = user.userName.value.trim();
      if (username.isEmpty) {
        return _ToolButton(
          icon: Icons.account_circle_outlined,
          tooltip: tr('登录'),
          onTap: () async {
            await loginDialog();
            await MdDevices.instance.refreshAccount();
          },
        );
      }
      final accountLabel = user.accountLabelWithHandle;
      return PopupMenuButton<_AccountAction>(
        tooltip: accountLabel,
        offset: const Offset(0, 32),
        color: MdColors.contentBg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: MdColors.cardBorder),
        ),
        onSelected: (action) {
          switch (action) {
            case _AccountAction.account:
              onAccount();
              break;
            case _AccountAction.logout:
              logOutConfirmDialog();
              break;
          }
        },
        itemBuilder: (_) => [
          PopupMenuItem<_AccountAction>(
            enabled: false,
            height: 36,
            child: Text(accountLabel, style: MdText.title),
          ),
          const PopupMenuDivider(height: 8),
          PopupMenuItem<_AccountAction>(
            value: _AccountAction.account,
            height: 36,
            child: Text(tr('个人中心'), style: MdText.body),
          ),
          PopupMenuItem<_AccountAction>(
            value: _AccountAction.logout,
            height: 36,
            child: Text(tr('退出登录'), style: MdText.body),
          ),
        ],
        child: const _MdToolTarget(
          hover: false,
          child: MdAccountAvatar(size: 22),
        ),
      );
    });
  }
}

class _ToolButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _ToolButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  State<_ToolButton> createState() => _ToolButtonState();
}

class _ToolButtonState extends State<_ToolButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: _MdToolTarget(
            hover: _hover,
            child: Icon(widget.icon, size: 18, color: MdColors.textSecondary),
          ),
        ),
      ),
    );
  }
}

/// Hit target of a top-bar tool button, sized like UU's: 48×48 on Windows
/// (the whole title-bar height) and a 34×22 pill on macOS.
class _MdToolTarget extends StatelessWidget {
  const _MdToolTarget({required this.hover, required this.child});

  final bool hover;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    final pill = Container(
      width: windows ? 36 : 34,
      height: windows ? 32 : 22,
      decoration: BoxDecoration(
        color: hover ? MdColors.sidebarSelected : Colors.transparent,
        borderRadius: BorderRadius.circular(windows ? 6 : 11),
      ),
      alignment: Alignment.center,
      child: child,
    );
    if (!windows) return pill;
    return SizedBox(width: 48, height: 48, child: Center(child: pill));
  }
}
