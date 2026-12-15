import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../devices.dart';
import '../theme.dart';

/// Drag-to-move and double-click-to-maximize/restore area for Windows/Linux
/// when the upstream frameless tab bar is hidden.
class MdWindowDragArea extends StatefulWidget {
  final Widget child;
  final bool enabled;
  const MdWindowDragArea({
    Key? key,
    required this.child,
    this.enabled = true,
  }) : super(key: key);

  @override
  State<MdWindowDragArea> createState() => _MdWindowDragAreaState();
}

class _MdWindowDragAreaState extends State<MdWindowDragArea> {
  int _lastClickTime = 0;

  void _onTap() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = now - _lastClickTime;
    final threshold = bind.getDoubleClickTime();
    if (_lastClickTime != 0 && elapsed < (threshold > 0 ? threshold : 500)) {
      _lastClickTime = 0;
      toggleMaximize(true).then((value) => stateGlobal.setMaximized(value));
    } else {
      _lastClickTime = now;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _onTap,
      onPanStart: (_) => startDragging(true),
      child: widget.child,
    );
  }
}

class MdTopBar extends StatelessWidget {
  final String title;
  final Peer? peer;
  const MdTopBar({Key? key, required this.title, this.peer}) : super(key: key);

  Widget _titleRow() {
    return Row(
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
      ],
    );
  }

  bool _showWindowButtons() {
    final tabBarShown = stateGlobal.showTabBar.isTrue;
    final multiTab = Get.isRegistered<DesktopTabController>() &&
        Get.find<DesktopTabController>().state.value.tabs.length > 1;
    return !(tabBarShown && multiTab);
  }

  @override
  Widget build(BuildContext context) {
    if (isMacOS) {
      return SizedBox(
        height: MdSizes.topBarHeight,
        child: Row(
          children: [
            Expanded(child: _titleRow()),
            const _ToolCluster(),
            const SizedBox(width: 12),
          ],
        ),
      );
    }

    final customChrome = (isWindows || isLinux) && !kUseCompatibleUiMode;
    return SizedBox(
      height: MdSizes.topBarHeight,
      child: Row(
        children: [
          Expanded(
            child: MdWindowDragArea(
              enabled: customChrome,
              child: SizedBox(
                height: MdSizes.topBarHeight,
                child: _titleRow(),
              ),
            ),
          ),
          const _ToolCluster(),
          if (customChrome)
            Obx(() {
              if (!_showWindowButtons()) {
                return const SizedBox(width: 12);
              }
              return const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(width: 12),
                  _WindowButtons(),
                ],
              );
            })
          else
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

class _WindowButtons extends StatelessWidget {
  const _WindowButtons();

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _WindowButton(
          icon: IconFont.min,
          tooltip: '最小化',
          onTap: () => windowManager.minimize(),
        ),
        Obx(() {
          final maximized = stateGlobal.isMaximized.isTrue;
          return _WindowButton(
            icon: maximized ? IconFont.restore : IconFont.max,
            tooltip: maximized ? '还原' : '最大化',
            onTap: () => toggleMaximize(true)
                .then((value) => stateGlobal.setMaximized(value)),
          );
        }),
        _WindowButton(
          icon: IconFont.close,
          tooltip: '关闭',
          isClose: true,
          onTap: () {
            // Match upstream WindowActionPanel's main-window close path so
            // _DesktopTabState.onWindowClose handles saving bounds and
            // hiding/closing cleanly instead of calling exit().
            Future.delayed(Duration.zero, () async {
              await windowManager.close();
            });
          },
        ),
      ],
    );
  }
}

class _WindowButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool isClose;
  const _WindowButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.isClose = false,
  });

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  static const _closeHoverBg = Color(0xFFC42B1C);
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final bg = _hover
        ? (widget.isClose ? _closeHoverBg : MdColors.sidebarHover)
        : Colors.transparent;
    final fg = _hover
        ? (widget.isClose ? Colors.white : MdColors.textPrimary)
        : MdColors.textSecondary;
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (_hover) setState(() => _hover = false);
            widget.onTap();
          },
          child: Container(
            width: 46,
            height: MdSizes.topBarHeight,
            color: bg,
            alignment: Alignment.center,
            child: Icon(widget.icon, size: 12, color: fg),
          ),
        ),
      ),
    );
  }
}
