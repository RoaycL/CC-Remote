import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:get/get.dart';

import '../devices.dart';
import '../pages/server_settings_page.dart';
import '../theme.dart';
import 'top_bar_popover.dart';

Future<void> openMdLogin() async {
  await loginDialog();
  await MdDevices.instance.refreshAccount();
}

class MdLoginButton extends StatelessWidget {
  const MdLoginButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: MdColors.accent,
          foregroundColor: Colors.white,
          minimumSize: const Size(108, 36),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        ),
        child: const Text('立即登录'),
      );
}

class MdAccountButton extends StatelessWidget {
  const MdAccountButton({
    super.key,
    required this.glass,
    required this.onAccount,
    required this.onDevices,
  });

  final bool glass;
  final VoidCallback onAccount;
  final VoidCallback onDevices;

  @override
  Widget build(BuildContext context) => Obx(() {
        final loggedIn = gFFI.userModel.userName.value.trim().isNotEmpty;
        return MdTopBarPopover(
          glass: glass,
          icon: Icons.account_circle_outlined,
          iconColor: loggedIn ? MdColors.accent : MdColors.textSecondary,
          tooltip: '账号',
          builder: (_, close) => Obx(() {
            final username = gFFI.userModel.userName.value.trim();
            if (username.isEmpty) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(14, 26, 14, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const _Avatar(),
                    const SizedBox(height: 12),
                    const Text(
                      '登录账号，解锁 MyDesk\n的设备同步与管理功能',
                      textAlign: TextAlign.center,
                      style: MdText.body,
                    ),
                    const SizedBox(height: 18),
                    MdLoginButton(onPressed: () {
                      close();
                      openMdLogin();
                    }),
                  ],
                ),
              );
            }
            return Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Stack(
                    alignment: Alignment.topCenter,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 13),
                        child: _Avatar(
                            initial: username.characters.first.toUpperCase()),
                      ),
                      Positioned(
                        right: 0,
                        child: MdToolButton(
                          icon: Icons.logout_rounded,
                          tooltip: '退出登录',
                          onPressed: () {
                            close();
                            logOutConfirmDialog();
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _masked(username),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MdText.h2,
                  ),
                  const SizedBox(height: 14),
                  MdPopoverRow(
                    icon: Icons.person_outline,
                    label: '个人中心',
                    glass: glass,
                    onPressed: () {
                      close();
                      onAccount();
                    },
                  ),
                  const SizedBox(height: 5),
                  AnimatedBuilder(
                    animation: MdDevices.instance,
                    builder: (_, __) => MdPopoverRow(
                      icon: Icons.devices_outlined,
                      label: '我的设备 ${MdDevices.instance.accountPeers.length} 台',
                      glass: glass,
                      onPressed: () {
                        close();
                        onDevices();
                      },
                    ),
                  ),
                  const SizedBox(height: 5),
                  MdPopoverRow(
                    icon: Icons.dns_outlined,
                    label: '服务器设置',
                    glass: glass,
                    onPressed: () {
                      close();
                      if (context.mounted) showMdServerSettings(context);
                    },
                  ),
                ],
              ),
            );
          }),
        );
      });
}

String _masked(String username) {
  final at = username.lastIndexOf('@');
  final local = (at > 0 ? username.substring(0, at) : username).characters;
  final domain = at > 0 ? username.substring(at) : '';
  if (local.length <= 2) return '•••$domain';
  final prefix = local.take(local.length >= 8 ? 3 : 1).toString();
  final suffix = local.length >= 8 ? local.takeLast(2).toString() : '';
  return '$prefix******$suffix$domain';
}

class _Avatar extends StatelessWidget {
  const _Avatar({this.initial});

  final String? initial;

  @override
  Widget build(BuildContext context) => CircleAvatar(
        radius: 24,
        backgroundColor:
            initial == null ? MdColors.sidebarHover : MdColors.accentSoft,
        foregroundColor:
            initial == null ? MdColors.textTertiary : MdColors.accent,
        child: initial == null
            ? const Icon(Icons.person_rounded, size: 30)
            : Text(initial!,
                style:
                    const TextStyle(fontSize: 21, fontWeight: FontWeight.w600)),
      );
}
