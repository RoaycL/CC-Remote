import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/recording_dialog.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_actions.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_utils.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart'
    show setPasswordDialog;
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart'
    show changeSocks5Proxy;
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../pages/server_settings_page.dart';
import '../theme.dart';
import 'service.dart';

part 'keyboard.dart';
part 'rows.dart';

enum MdSettingsTab {
  general('常规', Icons.settings_outlined),
  security('安全', Icons.lock_outline_rounded),
  keyboard('键盘', Icons.keyboard_alt_outlined),
  network('网络', Icons.language_rounded);

  const MdSettingsTab(this.label, this.icon);
  final String label;
  final IconData icon;
}

Future<void> showMdSettings(
  BuildContext context, {
  MdSettingsTab tab = MdSettingsTab.general,
}) async {
  final restricted = bind.isDisableSettings();
  final tabs = [
    if (!_hidden(kOptionHideGeneralSetting)) MdSettingsTab.general,
    if (!restricted &&
        !bind.isOutgoingOnly() &&
        !_hidden(kOptionHideSecuritySetting))
      MdSettingsTab.security,
    if (!bind.isIncomingOnly()) MdSettingsTab.keyboard,
    if (!restricted && !_hidden(kOptionHideNetworkSetting))
      MdSettingsTab.network,
  ];
  if (tabs.isEmpty) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _MdSettingsDialog(
      tabs: tabs,
      initialTab: tabs.contains(tab) ? tab : tabs.first,
    ),
  );
}

bool _hidden(String key) => bind.mainGetBuildinOption(key: key) == 'Y';

class _MdSettingsDialog extends StatefulWidget {
  const _MdSettingsDialog({required this.tabs, required this.initialTab});

  final List<MdSettingsTab> tabs;
  final MdSettingsTab initialTab;

  @override
  State<_MdSettingsDialog> createState() => _MdSettingsDialogState();
}

class _MdSettingsDialogState extends State<_MdSettingsDialog>
    with WindowListener {
  late MdSettingsTab _tab = widget.initialTab;
  late final _visited = <MdSettingsTab>{_tab};
  late final _installed = bind.mainIsInstalled();
  late final _outgoingOnly = bind.isOutgoingOnly();
  late final _languages = _loadLanguages();
  bool _securityUnlocked = false;
  bool _networkUnlocked = false;
  bool _busy = false;
  String? _error;

  bool get _securityLocked => _installed && !_securityUnlocked;
  bool get _networkLocked => _installed && !_networkUnlocked;

  @override
  void initState() {
    super.initState();
    if (isMacOS) windowManager.addListener(this);
  }

  @override
  void dispose() {
    if (isMacOS) windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowFocus() => _refresh();

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _run(Future<void> Function() action) async {
    if (!mounted || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      debugPrint('MyDesk settings operation failed: ${error.runtimeType}');
      if (mounted) _error = '设置操作失败，请重试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    final light = ThemeData.light().copyWith(
      platform: Theme.of(context).platform,
    );
    return Theme(
      data: light.copyWith(
        colorScheme: light.colorScheme.copyWith(primary: MdColors.accent),
        visualDensity: VisualDensity.compact,
      ),
      child: Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        backgroundColor: MdColors.sidebarBg,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 680),
          child: SizedBox(
            width: 640,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ColoredBox(
                  color: MdColors.contentBg,
                  child: Column(
                    children: [
                      SizedBox(
                        height: 40,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            const Center(child: Text('设置', style: MdText.h2)),
                            Align(
                              alignment: mac
                                  ? Alignment.centerLeft
                                  : Alignment.centerRight,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                                child: IconButton(
                                  tooltip: '关闭设置',
                                  onPressed: () => Navigator.of(context).pop(),
                                  icon: const Icon(Icons.close, size: 18),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Align(
                        alignment:
                            mac ? Alignment.center : Alignment.centerLeft,
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.fromLTRB(14, 0, 14, 9),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final tab in widget.tabs) _tabButton(tab),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: MdColors.cardBorder),
                if (_error case final error?)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
                    child: Text(error, style: MdText.body),
                  ),
                Flexible(
                  child: Stack(
                    alignment: Alignment.topLeft,
                    children: [
                      for (final tab in widget.tabs)
                        if (_visited.contains(tab))
                          Offstage(
                            key: ValueKey(tab),
                            offstage: tab != _tab,
                            child: ExcludeFocus(
                              excluding: tab != _tab,
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.all(18),
                                child: _content(tab),
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _tabButton(MdSettingsTab tab) {
    final selected = _tab == tab;
    final color = selected ? MdColors.accent : MdColors.textSecondary;
    return Semantics(
      selected: selected,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: TextButton(
          style: TextButton.styleFrom(
            foregroundColor: color,
            backgroundColor: selected ? MdColors.accentSoft : null,
            minimumSize: const Size(58, 46),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          onPressed: () => setState(() {
            _tab = tab;
            _visited.add(tab);
            _error = null;
          }),
          child: Column(
            children: [
              Icon(tab.icon, size: 21),
              const SizedBox(height: 2),
              Text(tab.label, style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _content(MdSettingsTab tab) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: switch (tab) {
          MdSettingsTab.general => _general(),
          MdSettingsTab.security => _security(),
          MdSettingsTab.keyboard => [const _KeyboardTab()],
          MdSettingsTab.network => _network(),
        },
      );

  Widget _unlockRow({required bool network}) {
    void unlocked() {
      if (!mounted) return;
      setState(() {
        if (network) {
          _networkUnlocked = true;
        } else {
          _securityUnlocked = true;
        }
      });
    }

    return _SettingsGroup(
      rows: [
        _SettingsRow(
          label: network ? '网络设置已锁定' : '安全设置已锁定',
          control: _SettingsButton(
            '解锁',
            _busy
                ? null
                : () {
                    final pin = bind.mainGetUnlockPin();
                    if (pin.isNotEmpty && !isUnlockPinDisabled()) {
                      checkUnlockPinDialog(pin, unlocked);
                    } else {
                      _run(() async {
                        if (await callMainCheckSuperUserPermission()) {
                          unlocked();
                        }
                      });
                    }
                  },
          ),
        ),
      ],
    );
  }

  Widget _boolRow(
    String label,
    String key, {
    String? description,
    bool local = false,
    bool enabled = true,
    bool? forcedValue,
  }) =>
      _SettingsRow(
        label: label,
        description: description,
        control: _SettingsSwitch(
          value: forcedValue ??
              (local
                  ? mainGetLocalBoolOptionSync(key)
                  : mainGetBoolOptionSync(key)),
          onChanged:
              !enabled || _busy || forcedValue != null || isOptionFixed(key)
                  ? null
                  : (value) => _run(() async {
                        if (local) {
                          await mainSetLocalBoolOption(key, value);
                        } else {
                          await mainSetBoolOption(key, value);
                        }
                      }),
        ),
      );

  Widget? _assistanceRow(
    String label, {
    required bool enabled,
    String? description,
  }) {
    final stopped = mainGetBoolOptionSync(kOptionStopService);
    final hideStop = _hidden(kOptionHideStopService);
    if (hideStop && !stopped) return null;
    return _SettingsRow(
      label: label,
      description: description,
      control: _SettingsSwitch(
        value: !stopped,
        onChanged: !enabled || _busy || isOptionFixed(kOptionStopService)
            ? null
            : (value) => _run(() => setMdAssistanceEnabled(value)),
      ),
    );
  }

  Widget _choiceRow(
    String label,
    String key,
    String value,
    Map<String, String> choices,
    Future<void> Function(String) setOption, {
    bool enabled = true,
    String? description,
  }) =>
      _SettingsRow(
        label: label,
        description: description,
        control: _SettingsChoice(
          value: choices.containsKey(value) ? value : choices.keys.first,
          choices: choices,
          onSelected: !enabled || _busy || isOptionFixed(key)
              ? null
              : (value) => _run(() => setOption(value)),
        ),
      );

  List<Widget> _general() {
    final service = _outgoingOnly
        ? null
        : _assistanceRow(
            '后台服务',
            enabled: true,
            description: _installed && (isWindows || isLinux)
                ? '启用后，系统会在开机时启动远程协助服务。'
                : '在后台接收远程协助连接。',
          );
    final startup = _startupRow();
    final wakeIncoming = widget.tabs.contains(MdSettingsTab.security);
    final wakeOutgoing = !bind.isIncomingOnly();
    return [
      if (service != null || startup != null)
        _SettingsGroup(
          title: '启动与服务',
          rows: [if (startup != null) startup, if (service != null) service],
        ),
      if (wakeIncoming && _securityLocked) _unlockRow(network: false),
      if (wakeIncoming || wakeOutgoing)
        _SettingsGroup(
          title: '保持唤醒',
          rows: [
            if (wakeIncoming)
              _boolRow(
                '接收远程协助时保持唤醒',
                kOptionKeepAwakeDuringIncomingSessions,
                description: '远程协助进行期间保持本机屏幕唤醒。',
                enabled: !_securityLocked,
              ),
            if (wakeOutgoing)
              _boolRow(
                '远控其他设备时保持唤醒',
                kOptionKeepAwakeDuringOutgoingSessions,
                description: '控制其他设备期间保持本机屏幕唤醒。',
                local: true,
              ),
          ],
        ),
      _SettingsGroup(
        title: '界面',
        rows: [
          FutureBuilder<Map<String, String>>(
            future: _languages,
            builder: (_, snapshot) {
              final languages = snapshot.data;
              if (languages == null) {
                return _SettingsRow(
                  label: '语言',
                  control: Text(
                    snapshot.hasError ? '无法加载语言' : '正在加载…',
                    style: MdText.caption,
                  ),
                );
              }
              return _choiceRow(
                '语言',
                kCommConfKeyLang,
                bind.mainGetLocalOption(key: kCommConfKeyLang),
                languages,
                (lang) async {
                  await bind.mainSetLocalOption(
                    key: kCommConfKeyLang,
                    value: lang,
                  );
                  bind.mainChangeLanguage(lang: lang);
                  await reloadAllWindows();
                },
              );
            },
          ),
          _choiceRow(
            '主题',
            kCommConfKeyTheme,
            MyTheme.getThemeModePreference().toShortString(),
            const {'system': '跟随系统', 'light': '浅色', 'dark': '深色'},
            (mode) => MyTheme.changeDarkMode(MyTheme.themeModeFromString(mode)),
          ),
        ],
      ),
    ];
  }

  Future<Map<String, String>> _loadLanguages() async {
    final languages = jsonDecode(await bind.mainGetLangs()) as List;
    return {
      defaultOptionLang: '跟随系统',
      for (final entry in languages) entry[0] as String: entry[1] as String,
    };
  }

  Widget? _startupRow() {
    if (_outgoingOnly || bind.isDisableInstallation()) return null;
    if (isMacOS && _installed) {
      final installed = bind.mainIsInstalledDaemon(prompt: false);
      return _SettingsRow(
        label: '开机自启动',
        description: '通过系统后台服务在启动或登录时提供远程访问。',
        control: installed
            ? const Text('服务已安装', style: MdText.caption)
            : _SettingsButton(
                '安装服务',
                _busy
                    ? null
                    : () {
                        bind.mainIsInstalledDaemon(prompt: true);
                        _refresh();
                      },
              ),
      );
    }
    if (isWindows && !_installed) {
      return _SettingsRow(
        label: '开机自启动',
        description: '安装 MyDesk 后可启用自动启动的系统服务。',
        control: _SettingsButton(
          '安装 MyDesk',
          _busy
              ? null
              : () => _run(() async {
                    await rustDeskWinManager.closeAllSubWindows();
                    if (mounted) bind.mainGotoInstall();
                  }),
        ),
      );
    }
    if (isWindows &&
        !mainGetBoolOptionSync(kOptionStopService) &&
        !bind.mainIsInstalledDaemon(prompt: false)) {
      return _SettingsRow(
        label: '开机自启动',
        description: '安装系统服务以支持开机后接收远程协助。',
        control: _SettingsButton(
          '安装服务',
          _busy || isOptionFixed(kOptionStopService)
              ? null
              : () => _run(() => setMdAssistanceEnabled(true)),
        ),
      );
    }
    return null;
  }

  List<Widget> _security() {
    final enabled = !_securityLocked;
    final service = _assistanceRow('允许他人远程协助', enabled: enabled);
    final method = bind.mainGetOptionSync(key: kOptionVerificationMethod);
    final approve = bind.mainGetOptionSync(key: kOptionApproveMode);
    final access = bind.mainGetOptionSync(key: kOptionAccessMode);
    final canChangePassword = !isChangePermanentPasswordDisabled();
    final showPin = _installed && !isUnlockPinDisabled();
    final pin = showPin ? bind.mainGetUnlockPin() : '';
    return [
      if (_securityLocked) _unlockRow(network: false),
      if (service != null) _SettingsGroup(title: '远程协助', rows: [service]),
      _SettingsGroup(
        title: '连接验证',
        rows: [
          _choiceRow(
            '连接审批',
            kOptionApproveMode,
            approve.isEmpty ? defaultOptionApproveMode : approve,
            {
              defaultOptionApproveMode: '密码或本机确认',
              'password': '使用密码',
              'click': '仅本机确认',
            },
            (mode) async {
              await gFFI.serverModel.setApproveMode(mode);
              await gFFI.serverModel.updatePasswordModel();
            },
            enabled: enabled,
          ),
          if (approve != 'click') ...[
            _choiceRow(
              '验证方式',
              kOptionVerificationMethod,
              method,
              const {
                kUseBothPasswords: '一次性或固定验证码',
                kUseTemporaryPassword: '仅一次性验证码',
                kUsePermanentPassword: '仅固定验证码',
              },
              _setVerificationMethod,
              enabled: enabled,
            ),
            if (canChangePassword)
              _SettingsRow(
                label: '固定验证码',
                control: _SettingsButton(
                  '修改',
                  !enabled || _busy || method == kUseTemporaryPassword
                      ? null
                      : () => setPasswordDialog(),
                ),
              ),
            _choiceRow(
              '临时验证码长度',
              'temporary-password-length',
              bind.mainGetOptionSync(key: 'temporary-password-length'),
              const {'6': '6 位', '8': '8 位', '10': '10 位'},
              (length) async {
                await gFFI.serverModel.setTemporaryPasswordLength(length);
                await gFFI.serverModel.updatePasswordModel();
              },
              enabled: enabled && method != kUsePermanentPassword,
            ),
          ],
        ],
      ),
      if (showPin)
        _SettingsGroup(
          title: '客户端锁定',
          rows: [
            _SettingsRow(
              label: '设置解锁 PIN',
              description: '使用 PIN 解锁安全和网络设置。',
              control: _SettingsButton(
                pin.isEmpty ? '设置' : '修改',
                !enabled || _busy
                    ? null
                    : () => changeUnlockPinDialog(pin, _refresh),
              ),
            ),
          ],
        ),
      _SettingsGroup(
        title: '远程权限',
        rows: [
          _choiceRow(
            '访问模式',
            kOptionAccessMode,
            access == 'full' || access == 'view'
                ? access
                : defaultOptionAccessMode,
            {defaultOptionAccessMode: '自定义权限', 'full': '完全访问', 'view': '仅查看'},
            (value) => bind.mainSetOption(key: kOptionAccessMode, value: value),
            enabled: enabled,
          ),
          for (final entry in const {
            kOptionEnableFileTransfer: '允许文件传输',
            kOptionEnableClipboard: '允许剪贴板',
            kOptionEnableAudio: '允许音频',
            kOptionEnableKeyboard: '允许键盘和鼠标',
          }.entries)
            _boolRow(
              entry.value,
              entry.key,
              enabled: enabled,
              forcedValue:
                  access == 'full' ? true : (access == 'view' ? false : null),
            ),
        ],
      ),
    ];
  }

  Future<void> _setVerificationMethod(String method) async {
    Future<void> apply() async {
      await gFFI.serverModel.setVerificationMethod(method);
      await gFFI.serverModel.updatePasswordModel();
    }

    if (method == kUsePermanentPassword &&
        !isChangePermanentPasswordDisabled() &&
        await bind.mainGetCommon(key: 'permanent-password-set') != 'true') {
      if (mounted) setPasswordDialog(notEmptyCallback: () => _run(apply));
    } else {
      await apply();
    }
  }

  List<Widget> _network() {
    final direct =
        !_outgoingOnly && widget.tabs.contains(MdSettingsTab.security);
    final proxy = !_hidden(kOptionHideProxySetting);
    final port =
        direct ? bind.mainGetOptionSync(key: kOptionDirectAccessPort) : '';
    return [
      if (_networkLocked && proxy) _unlockRow(network: true),
      if (proxy)
        _SettingsGroup(
          title: '代理',
          rows: [
            _SettingsRow(
              label: '代理设置',
              description: '为连接使用 SOCKS5 或 HTTP(S) 代理。',
              control: Builder(
                builder: (anchor) {
                  return _SettingsButton(
                    '代理选项 ▾',
                    _networkLocked || _busy || isOptionFixed('proxy-url')
                        ? null
                        : () => _run(() => _showProxyMenu(anchor)),
                  );
                },
              ),
            ),
          ],
        ),
      if (!_hidden(kOptionHideServerSetting))
        const _SettingsGroup(
          title: '服务器设置',
          rows: [MdServerSettingsPage(embedded: true)],
        ),
      if (direct && _securityLocked) _unlockRow(network: false),
      if (direct)
        _SettingsGroup(
          title: '直接 IP 访问',
          rows: [
            _boolRow(
              '允许通过 IP 连接',
              kOptionDirectServer,
              description: '允许其他设备通过本机 IP 地址和端口发起连接。',
              enabled: !_securityLocked,
            ),
            if (mainGetBoolOptionSync(kOptionDirectServer))
              _SettingsRow(
                label: '监听端口',
                control: _SettingsButton(
                  port.isEmpty ? '21118' : port,
                  _securityLocked ||
                          _busy ||
                          isOptionFixed(kOptionDirectAccessPort)
                      ? null
                      : () => _run(_editPort),
                ),
              ),
          ],
        ),
    ];
  }

  Future<void> _showProxyMenu(BuildContext anchor) async {
    final socks = await bind.mainGetSocks();
    if (!anchor.mounted || _tab != MdSettingsTab.network) return;
    final hasProxy = socks.isNotEmpty && socks.first.isNotEmpty;
    final overlay =
        Navigator.of(anchor).overlay!.context.findRenderObject() as RenderBox;
    final button = anchor.findRenderObject() as RenderBox;
    final choice = await showMenu<bool>(
      context: anchor,
      position: RelativeRect.fromSize(
        button.localToGlobal(Offset.zero, ancestor: overlay) & button.size,
        overlay.size,
      ),
      items: [
        CheckedPopupMenuItem(
          value: false,
          checked: !hasProxy,
          child: const Text('不使用代理'),
        ),
        CheckedPopupMenuItem(
          value: true,
          checked: hasProxy,
          child: const Text('配置 SOCKS5 / HTTP(S) 代理…'),
        ),
      ],
    );
    if (!mounted) return;
    if (choice == true) {
      changeSocks5Proxy();
    } else if (choice == false && hasProxy) {
      await bind.mainSetSocks(proxy: '', username: '', password: '');
    }
  }

  Future<void> _editPort() async {
    final current = bind.mainGetOptionSync(key: kOptionDirectAccessPort);
    final port = await showDialog<String>(
      context: context,
      builder: (_) => _PortDialog(initial: current),
    );
    if (port != null && port != current) {
      await bind.mainSetOption(key: kOptionDirectAccessPort, value: port);
    }
  }
}
