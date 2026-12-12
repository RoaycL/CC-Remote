// MyDesk 设置 — UI only. Data/actions come from settings_model.dart
// (MdSettings) and server_config.dart (MdServerSettings).
//
// macOS: a window-like sheet with a centered toolbar of icon tabs and grouped
// rounded cards on a light grey background (System Settings style).
// Windows/Linux: an in-content page with a big title, text tabs with an
// underline, and one card per row with a leading icon.
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show gFFI, showToast;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:get/get.dart' show Obx;

import '../account/md_login_sheet.dart';
import '../brand.dart';
import '../devices.dart';
import '../pages/account_page.dart';
import '../server_config.dart';
import '../wake/wake_model.dart';
import '../theme.dart';
import '../windows_ui_font.dart';
import '../widgets/relay_guide.dart';
import '../widgets/popover.dart';
import '../widgets/wake_setup_sheet.dart';
import 'settings_model.dart';
import 'settings_native.dart' show MdNativeSettings;
import '../remote/auto_unlock.dart'
    show mdAutoUnlockEnabled, mdSetAutoUnlockEnabled;
import '../i18n/i18n.dart';
import '../wallpaper/wallpaper_service.dart';
import '../widgets/remote_config_guard.dart';

enum MdSettingsTab {
  general,
  security,
  keyboard,
  network,
  account;

  String get label => switch (this) {
        general => tr('常规'),
        security => tr('安全'),
        keyboard => tr('键盘'),
        network => tr('网络'),
        account => switch (MdI18n.current) {
            MdLang.zhCN => '账号',
            MdLang.zhTW => '帳號',
            MdLang.en => 'Account',
          },
      };
}

extension on MdSettingsTab {
  IconData get icon => const [
        Icons.settings_outlined,
        Icons.lock_outline_rounded,
        Icons.keyboard_alt_outlined,
        Icons.language_rounded,
        Icons.person_outline_rounded,
      ][index];
}

bool get _mac => Platform.isMacOS;

/// macOS: opens the settings sheet. Windows/Linux callers should navigate to
/// [MdSettingsPage] inside the main window instead (sidebar 「设置」).
Future<void> showMdSettings(BuildContext context,
    {MdSettingsTab tab = MdSettingsTab.general}) async {
  // macOS 11+ with the native shell: a real preferences window.
  if (MdNativeSettings.available && await MdNativeSettings.open(context, tab)) {
    return;
  }
  if (!context.mounted) return;
  if (tab == MdSettingsTab.account && (!_mac || bind.isDisableAccount())) {
    tab = MdSettingsTab.general;
  }
  MdSettings.instance.load();
  MdServerSettings.instance.reload();
  await showGeneralDialog(
    context: context,
    barrierDismissible: true,
    barrierLabel: tr('关闭设置'),
    barrierColor: Colors.black.mdAlpha(0.18),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (_, __, ___) => mdThemed(
        Center(child: mdRemoteConfigGuard(_MacSettingsWindow(initial: tab)))),
    transitionBuilder: (_, a, __, child) {
      final c = CurvedAnimation(parent: a, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: c,
        child: ScaleTransition(
            scale: Tween(begin: 0.97, end: 1.0).animate(c), child: child),
      );
    },
  ).whenComplete(MdSettings.instance.lock);
}

/// 远程开机 footer while the wake agent is on; null when it is off.
String? mdWakeAgentStatus() {
  final agent = MdWakeAgent.instance;
  String two(int v) => v.toString().padLeft(2, '0');
  String? status;
  if (agent.enabled) {
    if (agent.running && agent.lastError == null) {
      final t = agent.lastWakeAt?.toLocal();
      status = t == null
          ? tr('代理运行中，正在等待开机请求。')
          : tr('代理运行中 · 上次代为开机 {0}月{1}日 {2}:{3}',
              [t.month, t.day, two(t.hour), two(t.minute)]);
    } else {
      status = switch (agent.lastError) {
        'sync_unavailable' || 'poll_unavailable' => tr('暂时连不上服务器，稍后会自动重试。'),
        'preference_write_failed' => tr('设置保存失败，请重试。'),
        'udp_send_failed' => tr('开机指令发送失败，请检查本机网络连接。'),
        'local_network_denied' =>
          tr('没有本地网络权限。请在「系统设置 → 隐私与安全性 → 本地网络」中允许 {0}。', [mdAppName]),
        'unauthorized' => tr('登录已过期，请重新登录账号。'),
        'starting' => tr('正在启动唤醒代理…'),
        'forbidden' => tr('这台设备的唤醒代理正由另一次登录使用，请稍后再试或在那边关闭。'),
        'limit_exceeded' => tr('这个账号的唤醒代理数量已达上限，请先在其他设备上关闭「作为唤醒代理」。'),
        'invalid_interface' => tr('没有找到可用的有线或无线网卡，暂时无法代为开机。'),
        'rate_limited' || 'too_many_polls' => tr('请求过于频繁，已暂停一会儿，稍后会自动恢复。'),
        _ => tr('登录账号后开始工作。'),
      };
    }
  }
  return status;
}

/// 「本机身份指纹」: what the other side checks before an IP connection.
String mdIpDirectInfoText(({String fingerprint, int port})? info) {
  if (info == null) return tr('正在读取…');
  final port = info.port > 0 ? tr('加密端口 {0}', [info.port]) : tr('直连服务正在启动…');
  return '${info.fingerprint}\n$port';
}

Future<void> mdCopyIpDirectFingerprint() async {
  final info = MdSettings.instance.ipDirectInfo;
  if (info == null) return;
  await Clipboard.setData(ClipboardData(text: info.fingerprint));
  showToast(tr('已复制'));
}

String mdWakeAgentHint() =>
    tr('开启后，同一局域网内、登录同一账号的其他设备关机或睡眠时，可以通过这台设备发送开机指令。适合一直开机的电脑，如 Mac mini。');

// ---------------------------------------------------------------- macOS shell

class _MacSettingsWindow extends StatefulWidget {
  final MdSettingsTab initial;
  const _MacSettingsWindow({required this.initial});

  @override
  State<_MacSettingsWindow> createState() => _MacSettingsWindowState();
}

class _MacSettingsWindowState extends State<_MacSettingsWindow> {
  late MdSettingsTab _tab = widget.initial;

  @override
  Widget build(BuildContext context) {
    final h = MediaQuery.of(context).size.height;
    return Material(
      type: MaterialType.transparency,
      child: Container(
        // Fixed size: switching tabs must not resize the window; long tabs
        // scroll inside it.
        // UU 4.50's Mac settings window is 640 wide with 20 pt margins.
        width: 640,
        height: (h - 60).clamp(320.0, 580.0),
        decoration: BoxDecoration(
          color: Colors.white, // UU: white window, light grey cards
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.black.mdAlpha(0.12), width: 0.5),
          boxShadow: const [
            BoxShadow(
                color: Color(0x33000000),
                blurRadius: 40,
                offset: Offset(0, 18)),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            _MacToolbar(tab: _tab, onTab: (t) => setState(() => _tab = t)),
            Expanded(
              child: _tab == MdSettingsTab.account
                  ? _TabBody(tab: _tab)
                  : SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                      child: _TabBody(tab: _tab),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MacToolbar extends StatelessWidget {
  final MdSettingsTab tab;
  final ValueChanged<MdSettingsTab> onTab;
  const _MacToolbar({required this.tab, required this.onTab});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFFBFBFC),
        border: Border(
            bottom: BorderSide(color: Colors.black.mdAlpha(0.08), width: 0.5)),
      ),
      child: Column(
        children: [
          SizedBox(
            width: double.infinity,
            height: 36,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Text(tr('设置'),
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: MdColors.textPrimary)),
                Positioned(
                  right: 8,
                  child: _CloseButton(
                      onTap: () => Navigator.of(context).maybePop()),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final t in MdSettingsTab.values)
                  if (t != MdSettingsTab.account ||
                      (_mac && !bind.isDisableAccount()))
                  _MacTabButton(
                      tab: t, selected: t == tab, onTap: () => onTab(t)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Quiet round × in the sheet's title row (a lone red traffic light looked
/// out of place on an in-window panel).
class _CloseButton extends StatefulWidget {
  final VoidCallback onTap;
  const _CloseButton({required this.onTap});

  @override
  State<_CloseButton> createState() => _CloseButtonState();
}

class _CloseButtonState extends State<_CloseButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tr('关闭'),
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 90),
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.black.mdAlpha(_hover ? 0.10 : 0.05),
            ),
            child: Icon(Icons.close_rounded,
                size: 14,
                color: _hover ? MdColors.textPrimary : MdColors.textSecondary),
          ),
        ),
      ),
    );
  }
}

class _MacTabButton extends StatefulWidget {
  final MdSettingsTab tab;
  final bool selected;
  final VoidCallback onTap;
  const _MacTabButton(
      {required this.tab, required this.selected, required this.onTap});

  @override
  State<_MacTabButton> createState() => _MacTabButtonState();
}

class _MacTabButtonState extends State<_MacTabButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final sel = widget.selected;
    final color = sel ? MdColors.accent : MdColors.textSecondary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 60,
          height: 50,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(
            color: sel
                ? Colors.black.mdAlpha(0.06)
                : _hover
                    ? Colors.black.mdAlpha(0.035)
                    : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(widget.tab.icon, size: 21, color: color),
              const SizedBox(height: 3),
              Text(widget.tab.label,
                  style: TextStyle(
                      fontSize: 11,
                      color: color,
                      fontWeight: sel ? FontWeight.w600 : FontWeight.w400)),
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------ Windows/Linux page

/// In-content settings page (Windows/Linux sidebar 「设置」).
class MdSettingsPage extends StatefulWidget {
  final MdSettingsTab initial;
  const MdSettingsPage({super.key, this.initial = MdSettingsTab.general});

  @override
  State<MdSettingsPage> createState() => _MdSettingsPageState();
}

class _MdSettingsPageState extends State<MdSettingsPage> {
  late MdSettingsTab _tab = widget.initial == MdSettingsTab.account
      ? MdSettingsTab.general
      : widget.initial;

  @override
  void initState() {
    super.initState();
    MdSettings.instance.load();
    MdServerSettings.instance.reload();
  }

  @override
  void dispose() {
    MdSettings.instance.lock();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFFF7F9FC),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(40, 28, 40, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(tr('设置'),
                style: mdWindowsUiWeight(const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                    color: MdColors.textPrimary))),
            const SizedBox(height: 22),
            Row(
              children: [
                for (final t in MdSettingsTab.values)
                  if (t != MdSettingsTab.account)
                  _WinTab(
                      tab: t,
                      selected: t == _tab,
                      onTap: () => setState(() => _tab = t)),
              ],
            ),
            const SizedBox(height: 18),
            _TabBody(tab: _tab),
          ],
        ),
      ),
    );
  }
}

class _WinTab extends StatefulWidget {
  final MdSettingsTab tab;
  final bool selected;
  final VoidCallback onTap;
  const _WinTab(
      {required this.tab, required this.selected, required this.onTap});

  @override
  State<_WinTab> createState() => _WinTabState();
}

class _WinTabState extends State<_WinTab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final sel = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.only(right: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(widget.tab.label,
                  style: mdWindowsUiWeight(TextStyle(
                      fontSize: 15,
                      color: sel || _hover
                          ? MdColors.textPrimary
                          : MdColors.textSecondary,
                      fontWeight: FontWeight.w400))),
              const SizedBox(height: 7),
              AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: sel ? 18 : 0,
                height: 3,
                decoration: BoxDecoration(
                    color: MdColors.accent,
                    borderRadius: BorderRadius.circular(2)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ tab contents

class _TabBody extends StatelessWidget {
  final MdSettingsTab tab;
  const _TabBody({required this.tab});

  @override
  Widget build(BuildContext context) {
    final s = MdSettings.instance;
    return AnimatedBuilder(
      animation: Listenable.merge(
          [s, MdServerSettings.instance, MdWakeAgent.instance]),
      builder: (context, _) {
        switch (tab) {
          case MdSettingsTab.general:
            return _general(context, s);
          case MdSettingsTab.security:
            return _Lockable(
              locked: s.securityLocked,
              blockChild: false,
              onUnlock: () => s.unlockSecurity(context),
              child: _security(context, s),
            );
          case MdSettingsTab.keyboard:
            return _keyboard(context, s);
          case MdSettingsTab.network:
            return const _NetworkTab();
          case MdSettingsTab.account:
            return Obx(() {
              final username = gFFI.userModel.userName.value;
              if (bind.isDisableAccount()) return const SizedBox.shrink();
              if (username.isEmpty) {
                return Center(
                  child: _Button(label: tr('登录'), primary: true, onTap: mdLogin),
                );
              }
              return AnimatedBuilder(
                animation: MdDevices.instance,
                builder: (_, __) => MdAccountPage(
                  key: ValueKey(username),
                  username: username,
                  devices: MdDevices.instance.accountPeers,
                ),
              );
            });
        }
      },
    );
  }

  Widget _general(BuildContext context, MdSettings s) {
    return _Sections(children: [
      if (s.canManageService)
        _Group(children: [
          _Row(
            icon: Icons.power_settings_new_rounded,
            title: s.serviceInstalled
                ? (_mac ? tr('开机自启动') : tr('开机自动启动'))
                : tr('安装后台服务'),
            desc: s.serviceInstalled
                ? null
                : tr('安装后可开机自启，并在锁屏或未登录时接受远程协助。'),
            trailing: s.serviceInstalled
                ? _Toggle(value: s.autoLaunch, onChanged: s.setAutoLaunch)
                : _Button(label: tr('安装'), onTap: s.installService),
          ),
        ]),
      _Group(children: [
        _Row(
          icon: Icons.wb_sunny_outlined,
          title: _mac ? tr('被控时保持这台 Mac 唤醒') : tr('被控时防止电脑休眠'),
          desc: tr('有人远程协助本机时，屏幕不会自动熄灭或进入睡眠。'),
          trailing: _Toggle(
              value: s.keepAwakeIncoming, onChanged: s.setKeepAwakeIncoming),
        ),
        _Row(
          icon: Icons.desktop_windows_outlined,
          title: tr('远控他人时保持唤醒'),
          desc: tr('远程控制其他设备期间，本机不会进入睡眠。'),
          trailing: _Toggle(
              value: s.keepAwakeOutgoing, onChanged: s.setKeepAwakeOutgoing),
        ),
        if (Platform.isMacOS || Platform.isWindows)
          _Row(
            icon: Icons.drive_folder_upload_outlined,
            title: tr('被控时拖拽文件显示发送浮窗'),
            desc: tr('开启后，可在被控时向主控端发送文件。'),
            trailing:
                _Toggle(value: s.dragOverlay, onChanged: s.setDragOverlay),
          ),
        if (s.supportsRemoveWallpaper)
          _Row(
            icon: Icons.wallpaper_outlined,
            title: tr('被控时隐藏桌面壁纸'),
            desc: tr('有人远程协助本机时，暂时换成纯色背景，画面更流畅；结束后自动恢复。'),
            trailing: _Toggle(
                value: s.removeWallpaper, onChanged: s.setRemoveWallpaper),
          ),
        if (Platform.isMacOS || Platform.isWindows)
          _Row(
            icon: Icons.close_rounded,
            title: tr('关闭窗口时'),
            trailing: _Select<bool>(
              value: s.closeWindowQuits,
              options: [
                _Opt(false, _mac ? tr('隐藏到菜单栏') : tr('隐藏至菜单栏')),
                _Opt(true, tr('退出主程序')),
              ],
              onChanged: s.setCloseWindowQuits,
            ),
          ),
        _Row(
          icon: Icons.pause_circle_outline,
          title: tr('空闲时暂停远控画面'),
          desc: tr('远控他人时长时间没有操作，自动暂停画面以节省流量，点击即可恢复。'),
          trailing: _Select<int>(
            value: s.idlePause,
            options: [
              for (final n in s.idlePauseChoices)
                _Opt(n, n == 0 ? tr('从不') : tr('{0} 分钟无操作', [n]))
            ],
            onChanged: s.setIdlePause,
          ),
        ),
      ]),
      if (!Platform.isAndroid && !Platform.isIOS) _wakeAgentGroup(context),
      _Group(children: [
        _Row(
          icon: Icons.translate_rounded,
          title: tr('语言'),
          trailing: _Select<String>(
            value: s.lang,
            options: [for (final e in s.langs) _Opt(e.key, e.value)],
            onChanged: s.setLang,
          ),
        ),
        if (Platform.isWindows || Platform.isMacOS)
          _Row(
            icon: Icons.science_outlined,
            title: tr('检查测试版'),
            desc: tr('点击“检查更新”时，同时查找预览版。'),
            trailing: _Toggle(
                value: s.checkPreview, onChanged: s.setCheckPreview),
          ),
      ]),
    ]);
  }

  Widget _wakeAgentGroup(BuildContext context) {
    final agent = MdWakeAgent.instance;
    final status = mdWakeAgentStatus();
    return _Group(
      header: tr('远程开机'),
      footer: status ?? mdWakeAgentHint(),
      children: [
        _Row(
          icon: Icons.settings_remote_outlined,
          title: tr('作为唤醒代理'),
          desc: tr('需要保持 {0} 运行并登录账号。', [mdAppName]),
          trailing: _Toggle(value: agent.enabled, onChanged: agent.setEnabled),
        ),
        _Row(
          icon: Icons.fact_check_outlined,
          title: tr('远程开机准备'),
          desc: tr('检查这台电脑能否被远程开机，或能否为其他电脑开机，并一键修复。'),
          trailing:
              _Button(label: tr('检查'), onTap: () => showMdWakeSetup(context)),
        ),
      ],
    );
  }

  Widget _security(BuildContext context, MdSettings s) {
    Widget guarded(Widget child) =>
        s.securityLocked ? IgnorePointer(child: child) : child;
    Widget lockedGroup(List<Widget> rows) => guarded(_Group(children: rows));
    return _Sections(children: [
      lockedGroup([
        _Row(
          icon: Icons.manage_accounts_outlined,
          title: tr('允许同账号设备直接控制'),
          desc: tr('登录同一账号的设备连接本机时，无需验证码，也无需本机确认。'),
          trailing: _Toggle(
              value: s.allowSameAccount, onChanged: s.setAllowSameAccount),
        ),
        StatefulBuilder(
          builder: (_, setLocal) => _Row(
            icon: Icons.lock_open_rounded,
            title: tr('连接时自动解锁'),
            desc:
                tr('对方电脑锁屏时，用你为它保存的锁屏密码自动解锁并进入桌面。在设备的「⋯」菜单或远控中的「控制中心」里设置锁屏密码。'),
            trailing: _Toggle(
              value: mdAutoUnlockEnabled(),
              onChanged: (v) async {
                await mdSetAutoUnlockEnabled(v);
                setLocal(() {});
              },
            ),
          ),
        ),
        _Row(
          icon: Icons.power_settings_new_rounded,
          title: tr('允许同账号设备远程重启/关机'),
          desc: tr('登录同一账号的设备可以在「更多工具」中让本机重启或关机。'),
          trailing: _Toggle(
              value: s.allowRemotePower, onChanged: s.setAllowRemotePower),
        ),
        AnimatedBuilder(
          animation: MdWallpapers.instance,
          builder: (_, __) => _Row(
            icon: Icons.wallpaper_rounded,
            title: tr('向同账号设备展示本机壁纸'),
            desc: tr('在「我的设备」中用本机壁纸作为设备图片，仅同账号可见。'),
            trailing: _Toggle(
                value: MdWallpapers.instance.shareEnabled,
                onChanged: MdWallpapers.instance.setShareEnabled),
          ),
        ),
      ]),
      _Group(children: [
        guarded(_Row(
          icon: Icons.verified_user_outlined,
          title: tr('连接本设备的确认方式'),
          trailing: _Select<MdApproveMode>(
            value: s.approveMode,
            options: [
              _Opt(MdApproveMode.both, tr('验证码或本机确认')),
              _Opt(MdApproveMode.password, tr('仅验证码')),
              _Opt(MdApproveMode.click, tr('仅本机点击确认')),
            ],
            onChanged: s.setApproveMode,
          ),
        )),
        if (s.approveMode != MdApproveMode.click)
          guarded(_Row(
            icon: Icons.password_rounded,
            title: tr('验证码类型'),
            trailing: _Select<MdVerifyMethod>(
              value: s.verifyMethod,
              options: [
                _Opt(MdVerifyMethod.both, tr('同时使用两种验证码')),
                _Opt(MdVerifyMethod.temporary, tr('仅一次性验证码')),
                _Opt(MdVerifyMethod.permanent, tr('仅固定验证码')),
              ],
              onChanged: s.setVerifyMethod,
            ),
          )),
        if (s.approveMode != MdApproveMode.click &&
            s.verifyMethod != MdVerifyMethod.permanent)
          guarded(_Row(
            icon: Icons.pin_outlined,
            title: tr('一次性验证码长度'),
            trailing: _Select<int>(
              value: s.tempPasswordLength,
              options: [
                for (final n in s.tempPasswordLengths) _Opt(n, tr('{0} 位', [n]))
              ],
              onChanged: s.setTempPasswordLength,
            ),
          )),
        if (s.approveMode != MdApproveMode.click &&
            s.verifyMethod != MdVerifyMethod.temporary)
          _Row(
            icon: Icons.key_rounded,
            title: tr('固定验证码'),
            desc: tr('设置后可用它随时连接本机，请妥善保管。'),
            trailing: _Button(
                label: tr('修改'),
                onTap: s.canChangePermanentPassword
                    ? () => s.changePermanentPassword(context)
                    : null),
          ),
      ]),
      guarded(_Group(header: tr('被远程协助时允许对方'), children: [
        _Row(
          icon: Icons.mouse_outlined,
          title: tr('控制键盘和鼠标'),
          trailing:
              _Toggle(value: s.enableKeyboard, onChanged: s.setEnableKeyboard),
        ),
        _Row(
          icon: Icons.content_paste_rounded,
          title: tr('使用剪贴板'),
          trailing: _Toggle(
              value: s.enableClipboard, onChanged: s.setEnableClipboard),
        ),
        _Row(
          icon: Icons.folder_copy_outlined,
          title: tr('传输文件'),
          trailing: _Toggle(
              value: s.enableFileTransfer, onChanged: s.setEnableFileTransfer),
        ),
        _Row(
          icon: Icons.volume_up_outlined,
          title: tr('听到本机声音'),
          trailing: _Toggle(value: s.enableAudio, onChanged: s.setEnableAudio),
        ),
        _Row(
          icon: Icons.videocam_outlined,
          title: tr('打开摄像头'),
          trailing: _Toggle(value: s.enableCamera, onChanged: s.setEnableCamera),
        ),
        _Row(
          icon: Icons.terminal_rounded,
          title: tr('使用终端'),
          trailing: _Toggle(value: s.enableTerminal, onChanged: s.setEnableTerminal),
        ),
        _Row(
          icon: Icons.swap_horiz_rounded,
          title: tr('端口映射'),
          trailing: _Toggle(value: s.enableTunnel, onChanged: s.setEnableTunnel),
        ),
        _Row(
          icon: Icons.restart_alt_rounded,
          title: tr('重启本机'),
          trailing: _Toggle(value: s.enableRemoteRestart, onChanged: s.setEnableRemoteRestart),
        ),
        _Row(
          icon: Icons.fiber_manual_record_outlined,
          title: tr('录制画面'),
          trailing: _Toggle(value: s.enableRecordSession, onChanged: s.setEnableRecordSession),
        ),
        if (s.supportsBlockInput)
          _Row(
            icon: Icons.block_outlined,
            title: tr('屏蔽本机输入'),
            trailing: _Toggle(value: s.enableBlockInput, onChanged: s.setEnableBlockInput),
          ),
        if (s.supportsPrivacyMode)
          _Row(
            icon: Icons.visibility_off_outlined,
            title: tr('防窥模式'),
            trailing: _Toggle(value: s.enablePrivacyMode, onChanged: s.setEnablePrivacyMode),
          ),
      ])),
      lockedGroup([
        _Row(
          icon: Icons.shield_outlined,
          title: tr('IP 白名单'),
          desc: s.whitelist.isEmpty
              ? tr('只允许指定的 IP 地址或网段连接本机。')
              : tr('仅允许：{0}', [s.whitelist.join('，')]),
          trailing: _Button(
              label: s.whitelist.isEmpty ? tr('设置') : tr('修改'),
              onTap: () => s.editWhitelist(context)),
        ),
      ]),
      if (_mac)
        lockedGroup([
          _Row(
            icon: Icons.monitor_outlined,
            title: tr('无显示器时使用虚拟显示器'),
            desc: tr(
                'Mac 没有接显示器（如 Mac mini）时，远程连接会临时创建一个虚拟显示器，断开后自动移除。需要 macOS 12 或更高版本。'),
            trailing: _Toggle(
                value: s.virtualDisplay, onChanged: s.setVirtualDisplay),
          ),
        ]),
      if (s.canUseUnlockPin)
        lockedGroup([
          _Row(
            icon: Icons.lock_person_outlined,
            title: tr('客户端锁定'),
            desc: tr('设置解锁 PIN，防止他人修改安全和网络设置。'),
            trailing: _Button(
                label: s.hasUnlockPin ? tr('修改 PIN') : tr('设置 PIN'),
                onTap: () => s.editUnlockPin(context)),
          ),
        ]),
    ]);
  }

  Widget _keyboard(BuildContext context, MdSettings s) {
    return _Sections(children: [
      _Group(
        header: tr('功能快捷键'),
        footer: tr('按下以下快捷键时，只在本机触发对应功能，不会发送到被控端。'),
        trailingAction: s.shortcutsEnabled
            ? _LinkButton(label: tr('还原默认'), onTap: s.resetShortcuts)
            : null,
        children: [
          _Row(
            icon: Icons.keyboard_command_key_rounded,
            title: tr('启用功能快捷键'),
            desc: s.shortcutsEnabled ? null : tr('开启后可在远控时用快捷键操作本机功能。'),
            trailing: _Toggle(
                value: s.shortcutsEnabled, onChanged: s.setShortcutsEnabled),
          ),
          if (s.shortcutsEnabled)
            for (final k in s.shortcuts)
              _Row(
                title: k.label,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (k.keys.isEmpty)
                      Text(tr('未设置'),
                          style: const TextStyle(
                              fontSize: 12, color: MdColors.textTertiary)),
                    for (final cap in k.keys) _Keycap(cap),
                    const SizedBox(width: 10),
                    _Button(
                        label: tr('编辑'),
                        onTap: () => s.editShortcut(context, k.id)),
                  ],
                ),
              ),
        ],
      ),
      if (s.keyboardModes.length > 1)
        _Group(
          header: tr('远控时的键盘输入'),
          children: [
            _Row(
              icon: Icons.keyboard_outlined,
              title: tr('键盘模式'),
              desc: tr('映射模式按物理按键发送；翻译模式按输入的字符发送。'),
              trailing: _Select<MdKeyboardMode>(
                value: s.keyboardMode,
                options: [
                  for (final m in s.keyboardModes)
                    _Opt(
                        m,
                        {
                          MdKeyboardMode.map: tr('映射模式'),
                          MdKeyboardMode.translate: tr('翻译模式'),
                          MdKeyboardMode.legacy: tr('传统模式'),
                        }[m]!),
                ],
                onChanged: s.setKeyboardMode,
              ),
            ),
          ],
        ),
    ]);
  }
}

// Network tab keeps its own text controllers, so it is stateful.
class _NetworkTab extends StatefulWidget {
  const _NetworkTab();

  @override
  State<_NetworkTab> createState() => _NetworkTabState();
}

class _NetworkTabState extends State<_NetworkTab> {
  final _id = TextEditingController();
  final _relay = TextEditingController();
  final _relayKey = TextEditingController();
  final _key = TextEditingController();
  final _api = TextEditingController();
  MdServerConfig? _loaded;

  MdServerSettings get _srv => MdServerSettings.instance;

  @override
  void initState() {
    super.initState();
    _fill();
  }

  void _fill() {
    final l = _srv.local;
    if (l == null || identical(l, _loaded)) return;
    _loaded = l;
    _id.text = l.idServer;
    _relay.text = l.relayServer;
    _relayKey.text = l.relayKey ?? '';
    _key.text = l.key;
    _api.text = mdApiServerFieldText(l.apiServer);
  }

  @override
  void dispose() {
    for (final c in [_id, _relay, _relayKey, _key, _api]) {
      c.dispose();
    }
    super.dispose();
  }

  MdServerConfig _draft() => MdServerConfig(
        idServer: _id.text.trim(),
        relayServer: _relay.text.trim(),
        relayKey: _relayKey.text.trim(),
        key: _key.text.trim(),
        apiServer: mdApiServerFromField(_api.text),
      );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
      animation: Listenable.merge([MdSettings.instance, _srv]),
      builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    _fill();
    final s = MdSettings.instance;
    final busy = _srv.busy;
    final builtIn = _srv.usePublicServer;
    return _Sections(children: [
      _Group(
        header: tr('中继服务器'),
        trailingAction: _LinkButton(
            label: tr('如何部署'), onTap: () => showMdRelayGuide(context)),
        footer: _srv.relaySyncError ??
            (_srv.loggedIn
                ? tr('中继设置会自动同步到你登录的其他设备。由你发起连接时，对方也会使用你的中继。')
                : tr('只在设备之间无法直连时使用。登录账号后，中继设置会自动同步到你的其他设备。')),
        children: [
          _FieldRow(
              label: tr('中继地址'),
              hint: tr('host 或 host:21117'),
              controller: _relay),
          _FieldRow(
              label: tr('中继密钥'),
              hint: tr('中继服务器的公钥，可留空'),
              controller: _relayKey,
              obscure: true),
        ],
      ),
      _Group(
        header: tr('ID 服务器'),
        footer: builtIn
            ? tr('当前使用内置 ID 服务器。如需使用自建服务器，填写地址和公钥后保存。')
            : (_srv.loggedIn
                ? tr('保存后会同步到你的账号，在其他设备登录即可自动使用。')
                : tr('登录账号后，服务器设置会随账号同步到你的其他设备。')),
        children: [
          _FieldRow(
              label: tr('ID 服务器'),
              hint: builtIn ? tr('留空使用内置服务器') : tr('host 或 host:21116'),
              controller: _id),
          _FieldRow(
              label: 'Key', hint: tr('服务器公钥'), controller: _key, obscure: true),
          _FieldRow(
              label: tr('账号服务器'),
              hint: tr('留空使用内置服务器'),
              controller: _api),
          _Row(
            title: _srv.message ?? (busy ? tr('正在处理…') : ''),
            muted: true,
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              _Button(
                  label: tr('测试连接'),
                  onTap: busy ? null : () => _srv.test(_draft())),
              const SizedBox(width: 8),
              if (_srv.loggedIn) ...[
                _Button(label: tr('从账号同步'), onTap: busy ? null : _srv.sync),
                const SizedBox(width: 8),
              ],
              _Button(
                  label: tr('保存'),
                  primary: true,
                  onTap: busy ? null : () => _srv.save(_draft())),
            ]),
          ),
        ],
      ),
      _Lockable(
        locked: s.networkLocked,
        onUnlock: () => s.unlockNetwork(context),
        child: _Group(children: [
          _Row(
            icon: Icons.public_rounded,
            title: tr('代理设置'),
            desc: s.proxySummary.isEmpty ? tr('不使用代理') : s.proxySummary,
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              if (s.proxySummary.isNotEmpty) ...[
                _Button(label: tr('清除'), onTap: s.clearProxy),
                const SizedBox(width: 8),
              ],
              _Button(label: tr('设置'), onTap: () => s.editProxy(context)),
            ]),
          ),
          _Row(
            icon: Icons.lan_outlined,
            title: tr('允许通过 IP 地址连接'),
            desc: tr('其他设备可输入本机 IP 地址直接连接，连接全程加密。同一局域网内按 ID 连接时会自动直连，无需开启。'),
            trailing: _Toggle(value: s.ipDirect, onChanged: s.setIpDirect),
          ),
          if (s.ipDirect)
            _Row(
              icon: Icons.fingerprint_rounded,
              title: tr('本机身份指纹'),
              desc: mdIpDirectInfoText(s.ipDirectInfo),
              muted: true,
              trailing: _Button(
                  label: tr('复制'),
                  onTap: s.ipDirectInfo == null
                      ? null
                      : mdCopyIpDirectFingerprint),
            ),
          _Row(
            icon: Icons.history_rounded,
            title: tr('兼容旧版客户端'),
            desc: tr('允许 RustDesk 等旧版客户端通过 IP 地址连接。这类连接不加密，只在可信的网络中开启。'),
            trailing:
                _Toggle(value: s.directAccess, onChanged: s.setDirectAccess),
          ),
        ]),
      ),
    ]);
  }
}

// --------------------------------------------------------------- building blocks

/// Shows the section's unlock control and optionally blocks all child input.
class _Lockable extends StatelessWidget {
  final bool locked;
  final bool blockChild;
  final VoidCallback onUnlock;
  final Widget child;
  const _Lockable(
      {required this.locked,
      this.blockChild = true,
      required this.onUnlock,
      required this.child});

  @override
  Widget build(BuildContext context) {
    if (!locked) return child;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          decoration: BoxDecoration(
            color: MdColors.accent.mdAlpha(0.08),
            borderRadius: BorderRadius.circular(_mac ? 10 : 6),
            border: Border.all(color: MdColors.accent.mdAlpha(0.18)),
          ),
          child: Row(children: [
            const Icon(Icons.lock_outline_rounded,
                size: 16, color: MdColors.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(tr('已开启客户端锁定，输入 PIN 解锁后可修改安全和网络设置。'),
                  style: TextStyle(fontSize: 13, color: MdColors.textPrimary)),
            ),
            _Button(label: tr('解锁'), primary: true, onTap: onUnlock),
          ]),
        ),
        SizedBox(height: _mac ? 14 : 10),
        IgnorePointer(
            ignoring: blockChild, child: Opacity(opacity: 0.55, child: child)),
      ],
    );
  }
}

class _Sections extends StatelessWidget {
  final List<Widget> children;
  const _Sections({required this.children});

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            children[i],
          ],
        ],
      );
}

/// macOS: one rounded white card holding hairline-separated rows.
/// Windows/Linux: each row is its own card (UU Windows look).
class _Group extends StatelessWidget {
  final String? header;
  final String? footer;
  final Widget? trailingAction;
  final List<Widget> children;
  const _Group(
      {this.header, this.footer, this.trailingAction, required this.children});

  @override
  Widget build(BuildContext context) {
    final rows = children;
    Widget body;
    if (_mac) {
      body = Container(
        decoration: BoxDecoration(
          color: MdColors.cardBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: MdColors.cardBorder, width: 0.5),
        ),
        child: Column(children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0)
              Container(
                  margin: const EdgeInsets.symmetric(horizontal: 10),
                  height: 0.5,
                  color: Colors.black.mdAlpha(0.08)),
            rows[i],
          ],
        ]),
      );
    } else {
      body = Column(children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              // UU Windows settings rows: radius 4, 1 px black 24/255 border.
              color: Colors.white,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: const Color(0x18000000)),
            ),
            child: rows[i],
          ),
        ],
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null || trailingAction != null)
          Padding(
            padding: EdgeInsets.fromLTRB(_mac ? 4 : 2, 0, 2, 8),
            child: Row(children: [
              if (header != null)
                Text(header!,
                    style: mdWindowsUiWeight(TextStyle(
                        fontSize: _mac ? 13 : 14,
                        fontWeight: _mac ? FontWeight.w600 : FontWeight.w400,
                        color: MdColors.textPrimary))),
              const Spacer(),
              if (trailingAction != null) trailingAction!,
            ]),
          ),
        body,
        if (footer != null)
          Padding(
            padding: EdgeInsets.fromLTRB(_mac ? 4 : 2, 7, 4, 0),
            child: Text(footer!,
                style: const TextStyle(
                    fontSize: 11.5, color: MdColors.textMuted, height: 1.4)),
          ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  final IconData? icon;
  final String title;
  final String? desc;
  final Widget? trailing;
  final bool muted;
  const _Row(
      {this.icon,
      required this.title,
      this.desc,
      this.trailing,
      this.muted = false});

  @override
  Widget build(BuildContext context) {
    final showIcon = icon != null && !_mac;
    return ConstrainedBox(
      // UU Mac: 40 pt rows (56 with a subtitle), text 10 pt from the card edge.
      constraints: BoxConstraints(minHeight: _mac ? 40 : 60),
      child: Padding(
        padding: EdgeInsets.symmetric(
            horizontal: _mac ? 10 : 18, vertical: _mac ? 8 : 12),
        child: Row(
          children: [
            if (showIcon) ...[
              Icon(icon, size: 22, color: MdColors.textPrimary),
              const SizedBox(width: 16),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title,
                      style: mdWindowsUiWeight(TextStyle(
                        fontSize: _mac ? 13 : 14.5,
                        fontWeight: muted && !MdWin.on
                            ? FontWeight.w400
                            : FontWeight.w500,
                        color:
                            muted ? MdColors.textMuted : MdColors.textPrimary,
                      ))),
                  if (desc != null && desc!.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(desc!,
                        style: mdWindowsUiWeight(TextStyle(
                            fontSize: _mac ? 11 : 12.5,
                            color: MdColors.textMuted,
                            height: 1.35))),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 16), trailing!],
          ],
        ),
      ),
    );
  }
}

class _FieldRow extends StatelessWidget {
  final String label;
  final String hint;
  final TextEditingController controller;
  final bool obscure;
  const _FieldRow(
      {required this.label,
      required this.hint,
      required this.controller,
      this.obscure = false});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(
          horizontal: _mac ? 14 : 18, vertical: _mac ? 7 : 10),
      child: Row(children: [
        SizedBox(
          width: 92,
          child: Text(label,
              style: TextStyle(
                  fontSize: _mac ? 13 : 14,
                  fontWeight: FontWeight.w500,
                  color: MdColors.textPrimary)),
        ),
        Expanded(
          child: SizedBox(
            height: 30,
            child: TextField(
              controller: controller,
              obscureText: obscure,
              style: const TextStyle(fontSize: 13, color: MdColors.textPrimary),
              cursorColor: MdColors.accent,
              cursorWidth: 1.5,
              decoration: InputDecoration(
                isDense: true,
                hintText: hint,
                hintStyle:
                    const TextStyle(fontSize: 13, color: MdColors.textTertiary),
                filled: true,
                fillColor: const Color(0xFFF4F5F7),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide:
                      const BorderSide(color: MdColors.accent, width: 1.2),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// iOS/macOS-style switch; on Windows prefixed with 「开/关」 like UU.
class _Toggle extends StatelessWidget {
  final bool value;
  final Future<void> Function(bool)? onChanged;
  const _Toggle({required this.value, this.onChanged});

  @override
  Widget build(BuildContext context) {
    final enabled = onChanged != null;
    // UU Mac switch: 38×21.
    final w = _mac ? 38.0 : 40.0;
    final h = _mac ? 21.0 : 22.0;
    final sw = GestureDetector(
      onTap: enabled ? () => onChanged!(!value) : null,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: w,
          height: h,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: !enabled
                ? const Color(0xFFE3E5E8)
                : value
                    ? MdColors.accent
                    : const Color(0xFFD9DCE1),
            borderRadius: BorderRadius.circular(h / 2),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: h - 4,
              height: h - 4,
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                      color: Color(0x33000000),
                      blurRadius: 2,
                      offset: Offset(0, 1)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (_mac) return sw;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text(value ? tr('开') : tr('关'),
          style: const TextStyle(fontSize: 13, color: MdColors.textPrimary)),
      const SizedBox(width: 10),
      sw,
    ]);
  }
}

class _Button extends StatefulWidget {
  final String label;
  final VoidCallback? onTap;
  final bool primary;
  const _Button({required this.label, this.onTap, this.primary = false});

  @override
  State<_Button> createState() => _ButtonState();
}

class _ButtonState extends State<_Button> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final p = widget.primary;
    final bg = p
        ? (enabled
            ? (_hover ? MdColors.accentLight : MdColors.accent)
            : MdColors.accent.mdAlpha(0.4))
        : (_hover && enabled
            ? const Color(0xFFE4E6EA)
            : const Color(0xFFEDEEF1));
    final fg = p
        ? Colors.white
        : (enabled ? MdColors.textPrimary : MdColors.actionDisabled);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          // UU Mac buttons: 26 high, 13 pt.
          height: _mac ? 26 : 30,
          padding: EdgeInsets.symmetric(horizontal: _mac ? 12 : 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: bg, borderRadius: BorderRadius.circular(_mac ? 6 : 6)),
          child: Text(widget.label,
              style: TextStyle(
                  fontSize: 13, color: fg, fontWeight: FontWeight.w500)),
        ),
      ),
    );
  }
}

class _LinkButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _LinkButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Text(label,
              style: const TextStyle(fontSize: 12, color: MdColors.accent)),
        ),
      );
}

class _Keycap extends StatelessWidget {
  final String cap;
  const _Keycap(this.cap);

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(left: 4),
        constraints: const BoxConstraints(minWidth: 24),
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: MdColors.accentSoft,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(cap,
            style: const TextStyle(
                fontSize: 12,
                color: MdColors.accent,
                fontWeight: FontWeight.w600)),
      );
}

class _Opt<T> {
  final T value;
  final String label;
  const _Opt(this.value, this.label);
}

/// Value + chevrons; opens a popover list (glass on macOS).
class _Select<T> extends StatelessWidget {
  final T value;
  final List<_Opt<T>> options;
  final Future<void> Function(T) onChanged;
  const _Select(
      {required this.value, required this.options, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    String label = '';
    for (final o in options) {
      if (o.value == value) label = o.label;
    }
    return Builder(builder: (anchor) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () async {
            final picked = await showMdPopover<T>(
              anchor: anchor,
              width: 200,
              gap: 4,
              // UU Windows QComboBox list (uu-qss 113–114): padding 4,
              // square corners, 44 px options in 14 px type.
              builder: (ctx) => MdMenuSurface(
                  radius: MdWin.on ? 2 : null,
                  padding: MdWin.on ? 4 : null,
                  children: [
                    for (final o in options)
                      MdMenuItem(
                        label: o.label,
                        height: MdWin.on ? 44 : null,
                        radius: MdWin.on ? 2 : null,
                        fontSize: MdWin.on ? 14 : null,
                        trailing: o.value == value
                            ? Icon(_mac ? Icons.check_rounded : Icons.circle,
                                size: _mac ? 15 : 7, color: MdColors.accent)
                            : null,
                        onTap: () => Navigator.of(ctx).pop(o.value),
                      ),
                  ]),
            );
            if (picked != null && picked != value) await onChanged(picked);
          },
          child: Container(
            height: _mac ? 24 : 32,
            // UU Windows QComboBox: R4, 1 px border, left padding 12, 14 px
            // text and a 24×24 arrow slot.
            padding: EdgeInsets.only(
                left: _mac ? 8 : 12, right: _mac ? 8 : (MdWin.on ? 4 : 12)),
            decoration: BoxDecoration(
              color: _mac
                  ? Colors.transparent
                  : MdWin.on
                      ? Colors.white
                      : const Color(0xFFF4F5F7),
              borderRadius: BorderRadius.circular(MdWin.on ? 4 : 6),
              border: MdWin.on ? Border.all(color: MdWin.fieldBorder) : null,
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(label.isEmpty ? '—' : label,
                  style: TextStyle(
                      fontSize: _mac
                          ? 13
                          : MdWin.on
                              ? 14
                              : 13.5,
                      color: MdColors.textPrimary)),
              SizedBox(width: MdWin.on ? 2 : 6),
              SizedBox(
                width: MdWin.on ? 24 : null,
                height: MdWin.on ? 24 : null,
                child: Icon(
                    _mac
                        ? Icons.unfold_more_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: _mac ? 15 : 18,
                    color: MdColors.textSecondary),
              ),
            ]),
          ),
        ),
      );
    });
  }
}
