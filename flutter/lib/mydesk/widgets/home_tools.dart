import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart' show kMainWindowId;
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';

import '../devices.dart';
import '../pages/server_settings_page.dart';
import '../theme.dart';
import 'account_popover.dart';
import 'glass.dart';
import 'incoming_banner.dart';
import 'top_bar_popover.dart';

class MdHomeTools extends StatelessWidget {
  const MdHomeTools({
    super.key,
    required this.glass,
    required this.onAccount,
    required this.onDevices,
  });

  final bool glass;
  final VoidCallback onAccount;
  final VoidCallback onDevices;

  @override
  Widget build(BuildContext context) {
    final controls = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        MdTopBarPopover(
          glass: glass,
          icon: Icons.tab_rounded,
          tooltip: '窗口',
          builder: (_, close) {
            final windows = rustDeskWinManager
                .getActiveWindows()
                .where((id) => id != kMainWindowId);
            return windows.isEmpty
                ? const _ToolMessage('没有打开的会话窗口')
                : _ToolRows(
                    children: [
                      for (final id in windows)
                        MdPopoverRow(
                          icon: Icons.desktop_windows_outlined,
                          label: '会话窗口 $id',
                          glass: glass,
                          onPressed: () async {
                            close();
                            try {
                              await WindowController.fromWindowId(id).focus();
                            } catch (error) {
                              debugPrint(
                                  'Unable to focus MyDesk session window: $error');
                            }
                          },
                        ),
                    ],
                  );
          },
        ),
        MdTopBarPopover(
          glass: glass,
          icon: Icons.notifications_none_rounded,
          tooltip: '通知',
          builder: (_, close) {
            final incoming = MdIncomingState.instance;
            return ListenableBuilder(
              listenable: incoming,
              builder: (_, __) => incoming.count == 0
                  ? const _ToolMessage('当前没有被控会话')
                  : _ToolRows(
                      children: [
                        MdPopoverRow(
                          icon: Icons.cast_connected_rounded,
                          label: '被控会话 · ${incoming.count}',
                          glass: glass,
                          onPressed: () {
                            close();
                            incoming.expand();
                          },
                        ),
                      ],
                    ),
            );
          },
        ),
        if (!bind.isDisableAccount())
          MdAccountButton(
            glass: glass,
            onAccount: onAccount,
            onDevices: onDevices,
          ),
        MdTopBarPopover(
          glass: glass,
          icon: Icons.menu_rounded,
          tooltip: '设置菜单',
          builder: (_, close) => _ToolRows(
            children: [
              MdPopoverRow(
                icon: Icons.refresh_rounded,
                label: '刷新设备',
                glass: glass,
                onPressed: () {
                  close();
                  MdDevices.instance.refresh();
                },
              ),
              MdPopoverRow(
                icon: Icons.dns_outlined,
                label: '服务器设置',
                glass: glass,
                onPressed: () {
                  close();
                  if (context.mounted) showMdServerSettings(context);
                },
              ),
              if (!bind.isDisableSettings())
                MdPopoverRow(
                  icon: Icons.settings_outlined,
                  label: '应用设置',
                  glass: glass,
                  onPressed: () {
                    close();
                    DesktopTabPage.onAddSetting();
                  },
                ),
            ],
          ),
        ),
      ],
    );
    final surface = Material(type: MaterialType.transparency, child: controls);
    if (!glass) return surface;
    return MdGlass(
      radius: 20,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: surface,
      ),
    );
  }
}

class _ToolMessage extends StatelessWidget {
  const _ToolMessage(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(16),
        child: Text(message, style: MdText.body),
      );
}

class _ToolRows extends StatelessWidget {
  const _ToolRows({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final child in children)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: child,
              ),
          ],
        ),
      );
}
