import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../account.dart';
import '../devices.dart';
import '../theme.dart';
import '../i18n/i18n.dart';

class MdAccountPage extends StatefulWidget {
  final String username;
  final Iterable<Peer> devices;

  const MdAccountPage({
    super.key,
    required this.username,
    required this.devices,
  });

  @override
  State<MdAccountPage> createState() => _MdAccountPageState();
}

class _MdAccountPageState extends State<MdAccountPage> {
  late Future<String> _email = fetchMdAccountEmail(widget.username);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(36, 24, 36, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _AccountCard(
                title: tr('账号信息'),
                children: [
                  _AccountRow(
                    label: tr('用户名'),
                    trailing:
                        SelectableText(widget.username, style: MdText.body),
                  ),
                  _AccountRow(
                    label: tr('邮箱'),
                    trailing: FutureBuilder<String>(
                      future: _email,
                      builder: (context, snapshot) {
                        if (snapshot.connectionState != ConnectionState.done) {
                          return Text(tr('加载中…'), style: MdText.caption);
                        }
                        if (snapshot.hasError) {
                          return TextButton(
                            style: _accountButtonStyle,
                            onPressed: () => setState(() =>
                                _email = fetchMdAccountEmail(widget.username)),
                            child: Text(tr('邮箱加载失败，重试')),
                          );
                        }
                        final email = snapshot.data ?? '';
                        return SelectableText(email.isEmpty ? tr('未设置') : email,
                            style: MdText.body);
                      },
                    ),
                  ),
                  _AccountRow(
                    label: tr('修改密码'),
                    trailing: const _WebAccountButton(),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      style: _accountButtonStyle,
                      onPressed: logOutConfirmDialog,
                      child: Text(tr('退出登录')),
                    ),
                  ),
                ],
              ),
              _AccountCard(
                title: tr('我的设备'),
                children: [
                  if (widget.devices.isEmpty)
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 10),
                      child: Text(tr('暂无账号设备'), style: MdText.caption),
                    ),
                  for (final peer in widget.devices)
                    _AccountRow(
                      label: mdDisplayName(peer),
                      detail: formatID(peer.id),
                      icon: mdPlatformIcon(peer),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircleAvatar(
                            radius: 3,
                            backgroundColor: peer.online
                                ? MdColors.online
                                : MdColors.offline,
                          ),
                          const SizedBox(width: 6),
                          Text(peer.online ? tr('在线') : tr('离线'),
                              style: MdText.caption),
                        ],
                      ),
                    ),
                ],
              ),
              _AccountCard(
                title: tr('账号管理'),
                children: [
                  _AccountRow(
                    label: tr('登录中的设备'),
                    detail: tr('查看登录会话和强制下线需要管理员权限'),
                    trailing: _WebAccountButton(),
                  ),
                  _AccountRow(
                    label: tr('远控记录'),
                    detail: tr('查看远控记录需要管理员权限'),
                    trailing: _WebAccountButton(),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const _AccountCard({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
      decoration: mdCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: MdText.h2),
          const SizedBox(height: 6),
          ...children,
        ],
      ),
    );
  }
}

class _AccountRow extends StatelessWidget {
  final String label;
  final String? detail;
  final IconData? icon;
  final Widget trailing;

  const _AccountRow({
    required this.label,
    required this.trailing,
    this.detail,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: MdColors.accent),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: MdText.item),
                if (detail != null) Text(detail!, style: MdText.caption),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Flexible(child: trailing),
        ],
      ),
    );
  }
}

final _accountButtonStyle =
    TextButton.styleFrom(foregroundColor: MdColors.accent);

class _WebAccountButton extends StatelessWidget {
  const _WebAccountButton();

  @override
  Widget build(BuildContext context) {
    return TextButton.icon(
      onPressed: openMdAccountCenter,
      style: _accountButtonStyle,
      icon: const Icon(Icons.open_in_new, size: 15),
      label: Text(tr('在网页账号中心管理')),
    );
  }
}
