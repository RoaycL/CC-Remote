import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:get/get.dart';

import '../devices.dart';
import '../theme.dart';

class MdTopBar extends StatelessWidget {
  final String title;
  final Peer? peer;
  const MdTopBar({Key? key, required this.title, this.peer}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MdSizes.topBarHeight,
      child: Row(
        children: [
          const SizedBox(width: 28),
          if (peer != null) ...[
            _StatusPill(online: peer!.online),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(title,
                      overflow: TextOverflow.ellipsis, style: MdText.title),
                ),
                if (peer != null) ...[
                  const SizedBox(width: 6),
                  const Icon(Icons.more_vert,
                      size: 18, color: MdColors.textSecondary),
                ],
              ],
            ),
          ),
          const _ToolCluster(),
          const SizedBox(width: 12),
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
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: online ? MdColors.pillDark : MdColors.pillGrey,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (online) ...[
            const CircleAvatar(radius: 3, backgroundColor: MdColors.online),
            const SizedBox(width: 4),
          ],
          Text(online ? '在线' : '离线',
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: online ? Colors.white : MdColors.textSecondary)),
        ],
      ),
    );
  }
}

/// Rounded "capsule" holding the global actions, top-right.
class _ToolCluster extends StatelessWidget {
  const _ToolCluster();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: MdColors.sidebarBg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: MdColors.cardBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ToolButton(
            icon: Icons.refresh_rounded,
            tooltip: '刷新设备',
            onTap: () => MdDevices.instance.refresh(),
          ),
          Obx(() {
            final logged = gFFI.userModel.isLogin;
            return _ToolButton(
              icon: logged
                  ? Icons.account_circle
                  : Icons.account_circle_outlined,
              tooltip: logged ? gFFI.userModel.userName.value : '登录',
              onTap: () => logged ? logOutConfirmDialog() : loginDialog(),
            );
          }),
          _ToolButton(
            icon: Icons.menu_rounded,
            tooltip: '设置',
            onTap: () => DesktopTabPage.onAddSetting(),
          ),
        ],
      ),
    );
  }
}

class _ToolButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _ToolButton(
      {required this.icon, required this.tooltip, required this.onTap});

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
          child: Container(
            width: 34,
            height: 28,
            decoration: BoxDecoration(
              color: _hover ? MdColors.sidebarSelected : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(widget.icon, size: 18, color: MdColors.textSecondary),
          ),
        ),
      ),
    );
  }
}
