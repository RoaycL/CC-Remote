import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show gFFI;
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../account.dart';
import '../account/profile.dart' show MdProfile, mdAvatarImage;
import '../account/profile_ui.dart';
import '../devices.dart';
import '../devices/device_actions.dart' show mdPeerOnline;
import '../devices/device_groups.dart' show isThisDevice;
import '../theme.dart';
import '../i18n/i18n.dart';
import '../native/md_shell.dart' show MdShell, mdPlatformSymbol;
import '../widgets/incoming_banner.dart' show MdIncomingState;

/// macOS native shell: what the native 「我的」 page needs beyond the
/// models: the email lookup and the avatar upload state.
class MdAccountNative extends ChangeNotifier {
  MdAccountNative._();
  static final instance = MdAccountNative._();

  String _username = '';
  int _lookup = 0;

  /// The email; null while loading or after a failure ([_emailFailed]).
  String? _email;
  bool _emailFailed = false;
  bool _busy = false;

  /// The page was opened for [username]: refresh the profile and email.
  void enter(String username) {
    MdProfile.sync(force: true);
    _username = username;
    _load();
  }

  void _load() {
    final lookup = ++_lookup;
    _email = null;
    _emailFailed = false;
    notifyListeners();
    fetchMdAccountEmail(_username).then((value) {
      if (lookup != _lookup) return;
      _email = value;
      notifyListeners();
    }, onError: (_) {
      if (lookup != _lookup) return;
      _emailFailed = true;
      notifyListeners();
    });
  }

  void _setBusy(bool busy) {
    _busy = busy;
    notifyListeners();
  }
}

/// The native 「我的」 page's state (MdAccountPage in md_shell.swift).
Map<String, Object?> mdAccountNative(String username, Iterable<Peer> peers) {
  final user = gFFI.userModel;
  final state = MdAccountNative.instance;
  final image = mdAvatarImage(user.avatar.value);
  final avatar =
      image is MemoryImage ? MdShell.image('avatar', image.bytes) : null;
  final devices = peers.toList()
    ..sort((a, b) =>
        isThisDevice(a) == isThisDevice(b) ? 0 : (isThisDevice(a) ? -1 : 1));
  final handle = '@$username';
  final email = state._email;
  return {
    'kind': 'account',
    if (avatar != null) 'avatar': avatar,
    'initial': mdAvatarInitial(user.displayNameOrUserName),
    'busy': state._busy,
    'avatarTip': tr('更换头像'),
    'avatarChange': tr('更换'),
    // Without a picture the avatar opens the file picker directly.
    if (user.avatar.value.isNotEmpty)
      'avatarMenu': [
        {'t': 'item', 'id': 0, 'label': tr('更换头像…')},
        {'t': 'item', 'id': 1, 'label': tr('移除头像'), 'destructive': true},
      ],
    'name': user.displayNameOrUserName,
    'nameTip': tr('修改昵称'),
    'handle': state._emailFailed
        ? '$handle · '
        : email == null
            ? '$handle · ${tr('加载中…')}'
            : '$handle · ${email.isEmpty ? tr('未设置邮箱') : email}',
    if (state._emailFailed) 'retry': tr('邮箱加载失败，重试'),
    'signOut': tr('退出登录'),
    'sections': [
      {
        'title': tr('账号安全'),
        'rows': [
          {
            'id': 'password',
            'symbol': 'lock',
            'label': tr('修改密码'),
            'value': tr('网页账号中心'),
          },
        ],
      },
      if (devices.isEmpty)
        {'title': tr('我的设备'), 'empty': tr('暂无账号设备'), 'rows': []},
      // 我的设备 grouped by online state, online first.
      for (final (title, group) in _onlineGroups(devices))
        {
          'title': title,
          'trailing': tr('{0} 台', [group.length]),
          'rows': [
            for (final p in group)
              {
                'symbol': mdPlatformSymbol(p),
                'label': mdDisplayName(p),
                if (isThisDevice(p)) 'tag': tr('本机'),
                'detail': p.platform,
                'online': mdPeerOnline(p),
                'status': mdPeerOnline(p) ? tr('在线') : tr('离线'),
              },
          ],
        },
    ],
  };
}

/// Runs what the native 「我的」 page reports. The whole page sits behind
/// mdRemoteConfigGuard ([blocked]).
Future<void> mdAccountNativeEvent(BuildContext context, String? id,
    Object? value, Future<bool> Function() blocked) async {
  if (await blocked() || !context.mounted) return;
  final state = MdAccountNative.instance;
  switch (id) {
    case 'avatar':
      if (state._busy) return;
      final action = value == 1 ? 'remove' : 'pick';
      await mdAvatarAction(context, action, state._setBusy);
    case 'nickname':
      await showMdNicknameDialog(context);
    case 'signOut':
      await mdConfirmLogOut(context);
    case 'retry':
      state._load();
    case 'row':
      if (value == 'password') await showMdPasswordChange(context);
  }
}

/// 「我的」: a profile header, then grouped list sections in the style of
/// macOS settings — whole rows are the click targets, with a quiet value and
/// arrow on the right instead of loose blue link buttons.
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
  void initState() {
    super.initState();
    MdProfile.sync(force: true);
  }

  @override
  Widget build(BuildContext context) {
    final devices = widget.devices.toList()
      ..sort((a, b) =>
          isThisDevice(a) == isThisDevice(b) ? 0 : (isThisDevice(a) ? -1 : 1));
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(36, 24, 36, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _ProfileHeader(
                username: widget.username,
                email: _email,
                onRetryEmail: () => setState(
                    () => _email = fetchMdAccountEmail(widget.username)),
              ),
              _Section(
                title: tr('账号安全'),
                children: [
                  _ListRow(
                    icon: Icons.lock_outline_rounded,
                    label: tr('修改密码'),
                    value: tr('网页账号中心'),
                    onTap: () => showMdPasswordChange(context),
                  ),
                ],
              ),
              if (devices.isEmpty)
                _Section(
                  title: tr('我的设备'),
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 16),
                      child: Text(tr('暂无账号设备'), style: MdText.caption),
                    ),
                  ],
                ),
              for (final (title, group) in _onlineGroups(devices))
                _Section(
                  title: title,
                  trailingTitle: tr('{0} 台', [group.length]),
                  children: [
                    for (final peer in group) _DeviceRow(peer: peer),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ header

class _ProfileHeader extends StatefulWidget {
  final String username;
  final Future<String> email;
  final VoidCallback onRetryEmail;

  const _ProfileHeader({
    required this.username,
    required this.email,
    required this.onRetryEmail,
  });

  @override
  State<_ProfileHeader> createState() => _ProfileHeaderState();
}

class _ProfileHeaderState extends State<_ProfileHeader> {
  bool _uploading = false;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 22),
      padding: const EdgeInsets.fromLTRB(18, 16, 16, 16),
      decoration: mdCard(),
      child: Row(
        children: [
          Builder(
            builder: (anchor) => Tooltip(
              message: tr('更换头像'),
              waitDuration: const Duration(milliseconds: 500),
              child: MdAccountAvatar(
                size: 56,
                busy: _uploading,
                onTap: () => mdChangeAvatar(
                  context,
                  anchor: anchor,
                  onBusy: (v) {
                    if (mounted) setState(() => _uploading = v);
                  },
                ),
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Obx(() => _NicknameLine(
                      name: gFFI.userModel.displayNameOrUserName,
                      onEdit: () => showMdNicknameDialog(context),
                    )),
                const SizedBox(height: 3),
                FutureBuilder<String>(
                  future: widget.email,
                  builder: (context, snapshot) {
                    final handle = '@${widget.username}';
                    if (snapshot.connectionState != ConnectionState.done) {
                      return Text('$handle · ${tr('加载中…')}',
                          style: MdText.caption);
                    }
                    if (snapshot.hasError) {
                      return Row(mainAxisSize: MainAxisSize.min, children: [
                        Text('$handle · ', style: MdText.caption),
                        _InlineLink(
                            label: tr('邮箱加载失败，重试'), onTap: widget.onRetryEmail),
                      ]);
                    }
                    final value = snapshot.data ?? '';
                    return SelectableText(
                        '$handle · ${value.isEmpty ? tr('未设置邮箱') : value}',
                        maxLines: 1,
                        style: MdText.caption);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          const _SignOutButton(),
        ],
      ),
    );
  }
}

/// Nickname with a pencil that appears on hover (always visible on touch).
class _NicknameLine extends StatefulWidget {
  final String name;
  final VoidCallback onEdit;
  const _NicknameLine({required this.name, required this.onEdit});

  @override
  State<_NicknameLine> createState() => _NicknameLineState();
}

class _NicknameLineState extends State<_NicknameLine> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onEdit,
        child: Tooltip(
          message: tr('修改昵称'),
          waitDuration: const Duration(milliseconds: 500),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
              child: Text(widget.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: MdColors.textPrimary)),
            ),
            const SizedBox(width: 6),
            AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: _hover ? 1 : 0.45,
              child: Icon(Icons.edit_outlined,
                  size: 14,
                  color: _hover ? MdColors.accent : MdColors.textTertiary),
            ),
          ]),
        ),
      ),
    );
  }
}

class _SignOutButton extends StatefulWidget {
  const _SignOutButton();

  @override
  State<_SignOutButton> createState() => _SignOutButtonState();
}

class _SignOutButtonState extends State<_SignOutButton> {
  bool _hover = false;

  static const _red = Color(0xFFE63E2A);

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: logOutConfirmDialog,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hover ? const Color(0xFFFFF1F1) : Colors.white,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
                color: _hover ? const Color(0xFFF6C9CA) : MdColors.cardBorder),
          ),
          child: Text(tr('退出登录'),
              style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: _hover ? _red : MdColors.textSecondary)),
        ),
      ),
    );
  }
}

class _InlineLink extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _InlineLink({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Text(label,
            style: const TextStyle(fontSize: 12, color: MdColors.accent)),
      ),
    );
  }
}

// ------------------------------------------------------------ sections

class _Section extends StatelessWidget {
  final String title;
  final String? trailingTitle;
  final List<Widget> children;

  const _Section(
      {required this.title, required this.children, this.trailingTitle});

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        rows.add(const Padding(
          padding: EdgeInsets.only(left: 56),
          child: Divider(height: 1, thickness: 1, color: MdColors.divider),
        ));
      }
      rows.add(children[i]);
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(title,
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: MdColors.textSecondary)),
                ),
                if (trailingTitle != null)
                  Text(trailingTitle!,
                      style: const TextStyle(
                          fontSize: 12, color: MdColors.textTertiary)),
              ],
            ),
          ),
          Container(
            clipBehavior: Clip.antiAlias,
            decoration: mdCard(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          ),
        ],
      ),
    );
  }
}

/// Leading glyph in a soft rounded tile, shared by every row.
class _Glyph extends StatelessWidget {
  final IconData icon;
  final bool dim;
  const _Glyph(this.icon, {this.dim = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: dim ? const Color(0xFFF0F1F3) : MdColors.accentSoft,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Icon(icon,
          size: 16, color: dim ? MdColors.offlineTile : MdColors.accent),
    );
  }
}

/// Whole-row target that opens the web account center; the trailing arrow
/// points out of the app to say so.
class _ListRow extends StatefulWidget {
  final IconData icon;
  final String label;
  final String? value;
  final VoidCallback onTap;

  const _ListRow({
    required this.icon,
    required this.label,
    required this.onTap,
    this.value,
  });

  @override
  State<_ListRow> createState() => _ListRowState();
}

class _ListRowState extends State<_ListRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          constraints: const BoxConstraints(minHeight: 54),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          color: _hover ? MdColors.cardHover : Colors.transparent,
          child: Row(
            children: [
              _Glyph(widget.icon),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(widget.label, style: MdText.item),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Text(widget.value ?? tr('前往管理'),
                  style: TextStyle(
                      fontSize: 12.5,
                      color: _hover ? MdColors.accent : MdColors.textMuted)),
              const SizedBox(width: 4),
              Icon(Icons.north_east_rounded,
                  size: 13,
                  color: _hover ? MdColors.accent : MdColors.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  final Peer peer;
  const _DeviceRow({required this.peer});

  @override
  Widget build(BuildContext context) {
    final self = isThisDevice(peer);
    return AnimatedBuilder(
      animation: MdIncomingState.instance,
      builder: (context, _) {
        final online = mdPeerOnline(peer);
        return Container(
          constraints: const BoxConstraints(minHeight: 54),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            children: [
              _Glyph(mdPlatformIcon(peer), dim: !online),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(mdDisplayName(peer),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MdText.item),
                        ),
                        if (self) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: MdColors.accentSoft,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(tr('本机'),
                                style: const TextStyle(
                                    fontSize: 10.5, color: MdColors.accent)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(peer.platform,
                        style: const TextStyle(
                            fontSize: 12,
                            color: MdColors.textTertiary,
                            fontFeatures: [FontFeature.tabularFigures()])),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              _StatusChip(online: online),
            ],
          ),
        );
      },
    );
  }
}

class _StatusChip extends StatelessWidget {
  final bool online;
  const _StatusChip({required this.online});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: online ? const Color(0xFFE8F8EC) : const Color(0xFFF0F1F3),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(
            radius: 3,
            backgroundColor: online ? MdColors.online : MdColors.offline,
          ),
          const SizedBox(width: 5),
          Text(online ? tr('在线') : tr('离线'),
              style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color:
                      online ? const Color(0xFF248A3D) : MdColors.textMuted)),
        ],
      ),
    );
  }
}

/// 我的设备 split into 在线设备 and 离线设备, skipping an empty group. Input
/// order (this device first) is kept inside each group.
List<(String, List<Peer>)> _onlineGroups(List<Peer> devices) {
  final online = devices.where(mdPeerOnline).toList();
  final offline = devices.where((p) => !mdPeerOnline(p)).toList();
  return [
    if (online.isNotEmpty) (tr('在线设备'), online),
    if (offline.isNotEmpty) (tr('离线设备'), offline),
  ];
}
