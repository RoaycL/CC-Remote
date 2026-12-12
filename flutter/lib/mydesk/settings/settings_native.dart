// macOS: 设置 as a native preferences window (MdSettingsWindow in
// custom/macos/md_shell.swift). Flutter describes the current tab as a form
// (groups of toggle / select / button / field / keys rows) and runs what the
// window reports; dialogs the actions open still show in the main window.
import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../brand.dart';
import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_shell.dart';
import '../remote/auto_unlock.dart'
    show mdAutoUnlockEnabled, mdSetAutoUnlockEnabled;
import '../lan/tailnet.dart';
import '../security/vault.dart';
import '../server_config.dart';
import '../wake/wake_model.dart';
import '../wallpaper/wallpaper_service.dart';
import '../widgets/relay_guide.dart';
import '../widgets/wake_setup_sheet.dart';
import 'settings_model.dart';
import 'settings_page.dart'
    show
        MdSettingsTab,
        mdCopyIpDirectFingerprint,
        mdIpDirectInfoText,
        mdWakeAgentHint,
        mdWakeAgentStatus;

typedef _Handler = FutureOr<void> Function(Object? value);

/// Collects one tab's rows and the handler behind every id.
class _Form {
  final groups = <Map<String, Object?>>[];
  final handlers = <String, _Handler>{};
  List<Map<String, Object?>>? _rows;

  void group(
      {String? header,
      String? footer,
      ({String id, String label, _Handler run})? action,
      bool locked = false,
      required void Function() rows}) {
    final list = _rows = [];
    rows();
    _rows = null;
    if (action != null) handlers[action.id] = action.run;
    groups.add({
      if (header != null) 'header': header,
      if (footer != null) 'footer': footer,
      if (action != null) 'action': {'id': action.id, 'label': action.label},
      if (locked) 'locked': true,
      'rows': list,
    });
  }

  void toggle(String id, String title, bool value, _Handler run,
      {String? desc}) {
    handlers[id] = run;
    _rows!.add({
      't': 'toggle',
      'id': id,
      'title': title,
      if (desc != null) 'desc': desc,
      'value': value,
    });
  }

  void select<T>(String id, String title, T value, List<(T, String)> options,
      FutureOr<void> Function(T) run,
      {String? desc}) {
    handlers[id] = (v) {
      if (v is int && v >= 0 && v < options.length && options[v].$1 != value) {
        return run(options[v].$1);
      }
    };
    _rows!.add({
      't': 'select',
      'id': id,
      'title': title,
      if (desc != null) 'desc': desc,
      'options': [for (final o in options) o.$2],
      'index': options.indexWhere((o) => o.$1 == value),
    });
  }

  Map<String, Object?> button(String id, String label, _Handler? run,
      {bool primary = false}) {
    if (run != null) handlers[id] = run;
    return {
      'id': id,
      'label': label,
      if (primary) 'primary': true,
      'enabled': run != null,
    };
  }

  void buttons(String title, List<Map<String, Object?>> buttons,
      {String? desc, bool muted = false, bool allowWhileLocked = false}) {
    _rows!.add({
      't': 'button',
      'title': title,
      if (allowWhileLocked) 'allowWhileLocked': true,
      if (desc != null) 'desc': desc,
      if (muted) 'muted': true,
      'buttons': buttons,
    });
  }

  void field(String id, String label, String placeholder, String value,
      Object revision,
      {bool secure = false}) {
    _rows!.add({
      't': 'field',
      'id': id,
      'label': label,
      'placeholder': placeholder,
      'value': value,
      // The window replaces what was typed only when this changes.
      'rev': '$revision',
      if (secure) 'secure': true,
    });
  }

  void keys(String title, List<String> keys, String empty,
      List<Map<String, Object?>> buttons) {
    _rows!.add({
      't': 'keys',
      'title': title,
      'keys': keys,
      'empty': empty,
      'buttons': buttons,
    });
  }
}

class MdNativeSettings {
  MdNativeSettings._();

  /// The native window needs the native main-window shell (macOS 11+ / Windows).
  static bool get available =>
      (Platform.isMacOS || Platform.isWindows) && MdShell.available == true;

  /// Whether the window is showing (sheets can attach to it).
  static bool get isOpen => _open;

  static BuildContext? _context;
  static MdSettingsTab _tab = MdSettingsTab.general;
  static bool _open = false;
  static String? _sent;
  static Map<String, _Handler> _handlers = const {};
  static final _sources = <Listenable>[
    MdSettings.instance,
    MdServerSettings.instance,
    MdWakeAgent.instance,
    MdWallpapers.instance,
    MdVault.instance,
    MdTailnet.instance,
  ];

  /// Shows the window on [tab]; [context] is the main window's, used for
  /// the dialogs that actions open.
  /// Returns false when the window could not be shown (fall back).
  static Future<bool> open(BuildContext context, MdSettingsTab tab) async {
    _context = context;
    _tab = tab;
    MdShell.onSettingsEvent = _onEvent;
    if (!_open) {
      _open = true;
      MdSettings.instance.load();
      MdServerSettings.instance.reload();
      unawaited(MdVault.instance.refresh());
      unawaited(MdTailnet.instance.refresh());
      for (final source in _sources) {
        source.addListener(_changed);
      }
    }
    _sent = null;
    final shown = await _send('settingsShow');
    if (shown != true) _close();
    return shown == true;
  }

  static void _changed() => _send('settingsUpdate');

  static Future<bool?> _send(String method) async {
    if (!_open) return null;
    final form = _build();
    _handlers = form.handlers;
    final state = {
      'title': tr('设置'),
      'tab': _tab.name,
      'tabs': [
        for (final t in MdSettingsTab.values)
          {'id': t.name, 'label': _tabLabel(t), 'symbol': _tabSymbol(t)},
      ],
      if (_lockText() != null) 'lock': _lockText(),
      'groups': form.groups,
    };
    final encoded = jsonEncode(state);
    if (method == 'settingsUpdate' && encoded == _sent) return null;
    _sent = encoded;
    return mdNativeCall<bool>(method, state);
  }

  static void _close() {
    if (!_open) return;
    _open = false;
    for (final source in _sources) {
      source.removeListener(_changed);
    }
    MdSettings.instance.lock();
  }

  static Future<void> _onEvent(String? id, Object? value) async {
    switch (id) {
      case '_closed':
        _close();
        return;
      case '_tab':
        _tab = MdSettingsTab.values
            .firstWhere((t) => t.name == value, orElse: () => _tab);
        _send('settingsUpdate');
        return;
    }
    final run = _handlers[id];
    final context = _context;
    if (run == null || context == null || !context.mounted) return;
    // Same rule as mdRemoteConfigGuard around the Flutter sheet.
    if (await mdRemoteBlocked()) return;
    await run(value);
    _send('settingsUpdate');
  }

  /// Actions that open a Flutter dialog bring the main window forward first.
  static Future<void> _dialog(
      Future<void> Function(BuildContext context) run) async {
    final context = _context;
    if (context == null || !context.mounted) return;
    await mdNativeCall('mainWindowFront');
    if (context.mounted) await run(context);
  }

  static String _tabLabel(MdSettingsTab t) =>
      [tr('常规'), tr('安全'), tr('键盘'), tr('网络')][t.index];

  static String _tabSymbol(MdSettingsTab t) => const [
        'gearshape',
        'lock',
        'keyboard',
        'network',
      ][t.index];

  static Map<String, Object?>? _lockText() {
    final s = MdSettings.instance;
    final locked = switch (_tab) {
      MdSettingsTab.security => s.securityLocked,
      MdSettingsTab.network => s.networkLocked,
      _ => false,
    };
    if (!locked) return null;
    return {
      'text': tr('已开启客户端锁定，输入 PIN 解锁后可修改安全和网络设置。'),
      'button': tr('解锁'),
    };
  }

  static _Form _build() {
    final form = _Form();
    form.handlers['_unlock'] = (_) => _dialog((c) =>
        _tab == MdSettingsTab.security
            ? MdSettings.instance.unlockSecurity(c)
            : MdSettings.instance.unlockNetwork(c));
    switch (_tab) {
      case MdSettingsTab.general:
        _general(form);
        if (Platform.isWindows || Platform.isMacOS) {
          final s = MdSettings.instance;
          form.group(rows: () {
            form.toggle('checkPreview', tr('检查测试版'), s.checkPreview,
                (v) => s.setCheckPreview(v == true),
                desc: tr('点击“检查更新”时，同时查找预览版。'));
          });
        }
      case MdSettingsTab.security:
        _security(form);
      case MdSettingsTab.keyboard:
        _keyboard(form);
      case MdSettingsTab.network:
        _network(form);
    }
    return form;
  }

  static void _general(_Form f) {
    final s = MdSettings.instance;
    if (s.canManageService) {
      f.group(rows: () {
        if (s.serviceInstalled) {
          f.toggle(
              'service',
              Platform.isMacOS ? tr('开机自启动') : tr('开机自动启动'),
              s.autoLaunch,
              (v) => s.setAutoLaunch(v == true));
        } else {
          f.buttons(tr('安装后台服务'),
              [f.button('install', tr('安装'), (_) => s.installService())],
              desc: tr('安装后可开机自启，并在锁屏或未登录时接受远程协助。'));
        }
      });
    }
    f.group(rows: () {
      f.toggle(
          'awakeIn',
          Platform.isMacOS ? tr('被控时保持这台 Mac 唤醒') : tr('被控时防止电脑休眠'),
          s.keepAwakeIncoming,
          (v) => s.setKeepAwakeIncoming(v == true),
          desc: tr('有人远程协助本机时，屏幕不会自动熄灭或进入睡眠。'));
      f.toggle('awakeOut', tr('远控他人时保持唤醒'), s.keepAwakeOutgoing,
          (v) => s.setKeepAwakeOutgoing(v == true),
          desc: tr('远程控制其他设备期间，本机不会进入睡眠。'));
      if (Platform.isMacOS || Platform.isWindows) {
        f.toggle('dragOverlay', tr('被控时拖拽文件显示发送浮窗'), s.dragOverlay,
            (v) => s.setDragOverlay(v == true),
            desc: tr('开启后，可在被控时向主控端发送文件。'));
      }
      if (s.supportsRemoveWallpaper) {
        f.toggle('wallpaper', tr('被控时隐藏桌面壁纸'), s.removeWallpaper,
            (v) => s.setRemoveWallpaper(v == true),
            desc: tr('有人远程协助本机时，暂时换成纯色背景，画面更流畅；结束后自动恢复。'));
      }
      if (Platform.isMacOS || Platform.isWindows) {
        f.select<bool>(
            'closeWindow',
            tr('关闭窗口时'),
            s.closeWindowQuits,
            [
              (false, Platform.isMacOS ? tr('隐藏到菜单栏') : tr('隐藏至菜单栏')),
              (true, tr('退出主程序')),
            ],
            s.setCloseWindowQuits);
      }
      f.select<int>(
          'idlePause',
          tr('空闲时暂停远控画面'),
          s.idlePause,
          [
            for (final n in s.idlePauseChoices)
              (n, n == 0 ? tr('从不') : tr('{0} 分钟无操作', [n]))
          ],
          s.setIdlePause,
          desc: tr('远控他人时长时间没有操作，自动暂停画面以节省流量，点击即可恢复。'));
    });
    final agent = MdWakeAgent.instance;
    f.group(
      header: tr('远程开机'),
      footer: mdWakeAgentStatus() ?? mdWakeAgentHint(),
      rows: () {
        f.toggle('wakeAgent', tr('作为唤醒代理'), agent.enabled,
            (v) => agent.setEnabled(v == true),
            desc: tr('需要保持 {0} 运行并登录账号。', [mdAppName]));
        f.buttons(
            tr('远程开机准备'),
            [
              f.button('wakeSetup', tr('检查'),
                  (_) => _dialog((c) => showMdWakeSetup(c))),
            ],
            desc: tr('检查这台电脑能否被远程开机，或能否为其他电脑开机，并一键修复。'));
      },
    );
    f.group(rows: () {
      f.select<String>('lang', tr('语言'), s.lang,
          [for (final e in s.langs) (e.key, e.value)], s.setLang);
    });
  }

  /// 端对端加密保险箱 (security/vault.dart).
  static void _vault(_Form f, bool locked) {
    final v = MdVault.instance;
    if (v.state == MdVaultState.unknown || v.state == MdVaultState.signedOut) {
      return;
    }
    _Handler? run(Future<void> Function(BuildContext) action) =>
        v.busy ? null : (_) => _dialog(action);
    f.group(
        header: tr('端对端加密保险箱'),
        footer: tr('保存在这里的内容先在本机加密再同步，服务器和其他人都无法读取。新设备需要输入保险箱口令，或由已解锁的设备核对校验码后允许。'),
        locked: locked,
        rows: () {
          switch (v.state) {
            case MdVaultState.none:
              f.buttons(tr('保险箱'),
                  [f.button('vaultCreate', tr('创建'), run(v.create), primary: true)],
                  desc: tr('这个账号还没有保险箱。'));
            case MdVaultState.locked:
            case MdVaultState.joining:
              f.buttons(
                  tr('保险箱'),
                  [
                    f.button('vaultJoin', tr('从其他设备取得'), run(v.join)),
                    f.button('vaultUnlock', tr('输入口令解锁'), run(v.unlock),
                        primary: true),
                  ],
                  desc: tr('本机尚未解锁。'));
              f.buttons(tr('忘记口令'),
                  [f.button('vaultReset', tr('清空保险箱'), run(v.reset))],
                  desc: tr('清空后保险箱里的内容无法恢复。'), muted: true);
            case MdVaultState.unlocked:
              f.buttons(
                  tr('保险箱'),
                  [
                    f.button('vaultChange', tr('修改口令'), run(v.changePassphrase)),
                    f.button('vaultLock', tr('在本机锁定'),
                        v.busy ? null : (_) => v.lock()),
                  ],
                  desc: tr('本机已解锁。'));
              for (final r in v.requests) {
                f.buttons(
                    tr('「{0}」请求使用保险箱', [r.deviceName]),
                    [
                      f.button('vaultReq_${r.id}', tr('核对并处理'),
                          run((c) => v.review(c, r)),
                          primary: true),
                    ],
                    desc: tr('核对对方屏幕上的校验码后再允许。'));
              }
            case MdVaultState.unknown:
            case MdVaultState.signedOut:
          }
        });
  }

  static void _security(_Form f) {
    final s = MdSettings.instance;
    final locked = s.securityLocked;
    f.group(
        locked: locked,
        rows: () {
          f.toggle('sameAccount', tr('允许同账号设备直接控制'), s.allowSameAccount,
              (v) => s.setAllowSameAccount(v == true),
              desc: tr('登录同一账号的设备连接本机时，无需验证码，也无需本机确认。'));
          f.toggle('autoUnlock', tr('连接时自动解锁'), mdAutoUnlockEnabled(),
              (v) => mdSetAutoUnlockEnabled(v == true),
              desc: tr(
                  '对方电脑锁屏时，用你为它保存的锁屏密码自动解锁并进入桌面。在设备的「⋯」菜单或远控中的「控制中心」里设置锁屏密码。'));
          f.toggle('remotePower', tr('允许同账号设备远程重启/关机'), s.allowRemotePower,
              (v) => s.setAllowRemotePower(v == true),
              desc: tr('登录同一账号的设备可以在「更多工具」中让本机重启或关机。'));
          f.toggle(
              'wallpaper',
              tr('向同账号设备展示本机壁纸'),
              MdWallpapers.instance.shareEnabled,
              (v) => MdWallpapers.instance.setShareEnabled(v == true),
              desc: tr('在「我的设备」中用本机壁纸作为设备图片，仅同账号可见。'));
        });
    f.group(
        locked: locked,
        rows: () {
          f.select<MdApproveMode>(
              'approve',
              tr('连接本设备的确认方式'),
              s.approveMode,
              [
                (MdApproveMode.both, tr('验证码或本机确认')),
                (MdApproveMode.password, tr('仅验证码')),
                (MdApproveMode.click, tr('仅本机点击确认')),
              ],
              s.setApproveMode);
          if (s.approveMode != MdApproveMode.click) {
            f.select<MdVerifyMethod>(
                'verify',
                tr('验证码类型'),
                s.verifyMethod,
                [
                  (MdVerifyMethod.both, tr('同时使用两种验证码')),
                  (MdVerifyMethod.temporary, tr('仅一次性验证码')),
                  (MdVerifyMethod.permanent, tr('仅固定验证码')),
                ],
                (m) => s.setVerifyMethod(m, context: _context));
          }
          if (s.approveMode != MdApproveMode.click &&
              s.verifyMethod != MdVerifyMethod.permanent) {
            f.select<int>(
                'tempLength',
                tr('一次性验证码长度'),
                s.tempPasswordLength,
                [
                  for (final n in s.tempPasswordLengths) (n, tr('{0} 位', [n]))
                ],
                s.setTempPasswordLength);
          }
          if (s.approveMode != MdApproveMode.click &&
              s.verifyMethod != MdVerifyMethod.temporary) {
            final canEdit = s.canChangePermanentPassword;
            f.buttons(
                tr('固定验证码'),
                [
                  f.button(
                      'permanent',
                      tr('修改'),
                      canEdit ? (_) => _dialog(s.changePermanentPassword) : null),
                ],
                desc: tr('设置后可用它随时连接本机，请妥善保管。'),
                allowWhileLocked: canEdit);
          }
        });
    _vault(f, locked);
    f.group(
        header: tr('被远程协助时允许对方'),
        locked: locked,
        rows: () {
          f.toggle('keyboard', tr('控制键盘和鼠标'), s.enableKeyboard,
              (v) => s.setEnableKeyboard(v == true));
          f.toggle('clipboard', tr('使用剪贴板'), s.enableClipboard,
              (v) => s.setEnableClipboard(v == true));
          f.toggle('files', tr('传输文件'), s.enableFileTransfer,
              (v) => s.setEnableFileTransfer(v == true));
          f.toggle('audio', tr('听到本机声音'), s.enableAudio,
              (v) => s.setEnableAudio(v == true));
          f.toggle('camera', tr('打开摄像头'), s.enableCamera,
              (v) => s.setEnableCamera(v == true));
          f.toggle('terminal', tr('使用终端'), s.enableTerminal,
              (v) => s.setEnableTerminal(v == true));
          f.toggle('tunnel', tr('端口映射'), s.enableTunnel,
              (v) => s.setEnableTunnel(v == true));
          f.toggle('restart', tr('重启本机'), s.enableRemoteRestart,
              (v) => s.setEnableRemoteRestart(v == true));
          f.toggle('record', tr('录制画面'), s.enableRecordSession,
              (v) => s.setEnableRecordSession(v == true));
          if (s.supportsBlockInput) {
            f.toggle('blockInput', tr('屏蔽本机输入'), s.enableBlockInput,
                (v) => s.setEnableBlockInput(v == true));
          }
          if (s.supportsPrivacyMode) {
            f.toggle('privacy', tr('防窥模式'), s.enablePrivacyMode,
                (v) => s.setEnablePrivacyMode(v == true));
          }
        });
    f.group(
        locked: locked,
        rows: () {
          final list = s.whitelist;
          f.buttons(
              tr('IP 白名单'),
              [
                f.button('whitelist', list.isEmpty ? tr('设置') : tr('修改'),
                    (_) => _dialog(s.editWhitelist)),
              ],
              desc: list.isEmpty
                  ? tr('只允许指定的 IP 地址或网段连接本机。')
                  : tr('仅允许：{0}', [list.join('，')]));
        });
    if (Platform.isMacOS) {
      f.group(
          locked: locked,
          rows: () {
            f.toggle('virtualDisplay', tr('无显示器时使用虚拟显示器'), s.virtualDisplay,
                (v) => s.setVirtualDisplay(v == true),
                desc: tr(
                    'Mac 没有接显示器（如 Mac mini）时，远程连接会临时创建一个虚拟显示器，断开后自动移除。需要 macOS 12 或更高版本。'));
          });
    }
    if (s.canUseUnlockPin) {
      f.group(
          locked: locked,
          rows: () {
            f.buttons(
                tr('客户端锁定'),
                [
                  f.button('pin', s.hasUnlockPin ? tr('修改 PIN') : tr('设置 PIN'),
                      (_) => _dialog(s.editUnlockPin)),
                ],
                desc: tr('设置解锁 PIN，防止他人修改安全和网络设置。'));
            if (s.touchIdAvailable) {
              f.toggle('touchId', tr('启用触控ID保护密码信息'), s.touchIdProtect,
                  (v) => s.setTouchIdProtect(v == true),
                  desc: tr('开启后，使用已保存的锁屏密码解锁对方电脑、解除客户端锁定前，需要验证触控 ID。'));
            }
          });
    }
  }

  static void _keyboard(_Form f) {
    final s = MdSettings.instance;
    f.group(
      header: tr('功能快捷键'),
      footer: tr('按下以下快捷键时，只在本机触发对应功能，不会发送到被控端。'),
      action: s.shortcutsEnabled
          ? (
              id: 'resetShortcuts',
              label: tr('还原默认'),
              run: (_) => s.resetShortcuts()
            )
          : null,
      rows: () {
        f.toggle('shortcuts', tr('启用功能快捷键'), s.shortcutsEnabled,
            (v) => s.setShortcutsEnabled(v == true),
            desc: s.shortcutsEnabled ? null : tr('开启后可在远控时用快捷键操作本机功能。'));
        if (s.shortcutsEnabled) {
          for (final k in s.shortcuts) {
            f.keys(k.label, k.keys, tr('未设置'), [
              f.button('key:${k.id}', tr('编辑'),
                  (_) => _dialog((c) => s.editShortcut(c, k.id))),
            ]);
          }
        }
      },
    );
    // UU 仅控制端响应的快捷键: only the macOS grab can hand a chord back.
    if (Platform.isMacOS) {
      f.group(
        header: tr('仅控制端响应的快捷键'),
        footer: tr('远控时按下以下快捷键，仅在控制端本地响应，不会发送到被控端。'),
        action: (
          id: 'addLocalShortcut',
          label: tr('添加控制端快捷键'),
          run: (_) => _dialog((c) => s.editLocalShortcut(c)),
        ),
        rows: () {
          final chords = s.localShortcuts;
          if (chords.isEmpty) {
            f.keys(tr('控制端快捷键'), const [], tr('未设置'), [
              f.button('addLocalShortcutRow', tr('添加'),
                  (_) => _dialog((c) => s.editLocalShortcut(c))),
            ]);
          }
          for (var i = 0; i < chords.length; i++) {
            f.keys(tr('控制端快捷键 {0}', ['${i + 1}']), chords[i], tr('未设置'), [
              f.button('localKey:$i', tr('编辑'),
                  (_) => _dialog((c) => s.editLocalShortcut(c, i))),
              f.button('localDel:$i', tr('删除'),
                  (_) => s.removeLocalShortcut(i)),
            ]);
          }
        },
      );
    }
    if (s.keyboardModes.length > 1) {
      f.group(
          header: tr('远控时的键盘输入'),
          rows: () {
            f.select<MdKeyboardMode>(
                'keyboardMode',
                tr('键盘模式'),
                s.keyboardMode,
                [
                  for (final m in s.keyboardModes)
                    (
                      m,
                      {
                        MdKeyboardMode.map: tr('映射模式'),
                        MdKeyboardMode.translate: tr('翻译模式'),
                        MdKeyboardMode.legacy: tr('传统模式'),
                      }[m]!
                    ),
                ],
                s.setKeyboardMode,
                desc: tr('映射模式按物理按键发送；翻译模式按输入的字符发送。'));
          });
    }
  }

  static void _network(_Form f) {
    final s = MdSettings.instance;
    final srv = MdServerSettings.instance;
    final local = srv.local;
    final rev = identityHashCode(local);
    final busy = srv.busy;
    final builtIn = srv.usePublicServer;
    MdServerConfig draft(Object? value) {
      final fields = (value is Map ? value['fields'] : null) as Map? ?? {};
      String text(String id) => '${fields[id] ?? ''}'.trim();
      return MdServerConfig(
        idServer: text('idServer'),
        relayServer: text('relay'),
        relayKey: text('relayKey'),
        key: text('key'),
        apiServer: mdApiServerFromField(text('api')),
      );
    }

    f.group(
      header: tr('中继服务器'),
      action: (
        id: 'relayGuide',
        label: tr('如何部署'),
        run: (_) => _dialog(showMdRelayGuide)
      ),
      footer: srv.relaySyncError ??
          (srv.loggedIn
              ? tr('中继设置会自动同步到你登录的其他设备。由你发起连接时，对方也会使用你的中继。')
              : tr('只在设备之间无法直连时使用。登录账号后，中继设置会自动同步到你的其他设备。')),
      rows: () {
        f.field('relay', tr('中继地址'), tr('host 或 host:21117'),
            local?.relayServer ?? '', rev);
        f.field('relayKey', tr('中继密钥'), tr('中继服务器的公钥，可留空'),
            local?.relayKey ?? '', rev,
            secure: true);
      },
    );
    f.group(
      header: tr('ID 服务器'),
      footer: builtIn
          ? tr('当前使用内置 ID 服务器。如需使用自建服务器，填写地址和公钥后保存。')
          : (srv.loggedIn
              ? tr('保存后会同步到你的账号，在其他设备登录即可自动使用。')
              : tr('登录账号后，服务器设置会随账号同步到你的其他设备。')),
      rows: () {
        f.field(
            'idServer',
            tr('ID 服务器'),
            builtIn ? tr('留空使用内置服务器') : tr('host 或 host:21116'),
            local?.idServer ?? '',
            rev);
        f.field('key', tr('Key'), tr('服务器公钥'), local?.key ?? '', rev, secure: true);
        f.field('api', tr('账号服务器'), tr('留空使用内置服务器'),
            mdApiServerFieldText(local?.apiServer ?? ''), rev);
        f.buttons(
            srv.message ?? (busy ? tr('正在处理…') : ''),
            [
              f.button(
                  'test', tr('测试连接'), busy ? null : (v) => srv.test(draft(v))),
              if (srv.loggedIn)
                f.button('sync', tr('从账号同步'), busy ? null : (_) => srv.sync()),
              f.button(
                  'save', tr('保存'), busy ? null : (v) => srv.save(draft(v)),
                  primary: true),
            ],
            muted: true);
      },
    );
    f.group(
        locked: s.networkLocked,
        rows: () {
          f.buttons(
              tr('代理设置'),
              [
                if (s.proxySummary.isNotEmpty)
                  f.button('clearProxy', tr('清除'), (_) => s.clearProxy()),
                f.button('proxy', tr('设置'), (_) async {
                  if (Platform.isWindows) {
                    final context = _context;
                    await s.editWindowsProxy(() =>
                        _open &&
                        _tab == MdSettingsTab.network &&
                        context?.mounted == true &&
                        identical(_context, context));
                    return;
                  }
                  if (!Platform.isMacOS) return _dialog(s.editProxy);
                  final context = _context;
                  if (context == null || !context.mounted) return;
                  await s.editMacProxy(context,
                      settingsActive: () => _open &&
                          _tab == MdSettingsTab.network &&
                          identical(_context, context));
                }),
              ],
              desc: s.proxySummary.isEmpty ? tr('不使用代理') : s.proxySummary);
          f.toggle('ipDirect', tr('允许通过 IP 地址连接'), s.ipDirect,
              (v) => s.setIpDirect(v == true),
              desc: tr('其他设备可输入本机 IP 地址直接连接，连接全程加密。同一局域网内按 ID 连接时会自动直连，无需开启。'));
          if (s.ipDirect) {
            f.buttons(
                tr('本机身份指纹'),
                [
                  f.button(
                      'copyFingerprint',
                      tr('复制'),
                      s.ipDirectInfo == null
                          ? null
                          : (_) => mdCopyIpDirectFingerprint()),
                ],
                desc: mdIpDirectInfoText(s.ipDirectInfo));
          }
          f.toggle('directAccess', tr('兼容旧版客户端'), s.directAccess,
              (v) => s.setDirectAccess(v == true),
              desc: tr('允许 RustDesk 等旧版客户端通过 IP 地址连接。这类连接不加密，只在可信的网络中开启。'));
        });
    _tailnet(f, s.networkLocked);
  }

  /// 内置 Tailscale (lan/tailnet.dart).
  static void _tailnet(_Form f, bool locked) {
    final t = MdTailnet.instance;
    if (t.state == 'unknown' || t.state == 'unavailable') return;
    _Handler? run(Future<void> Function(BuildContext) action) =>
        t.busy ? null : (_) => _dialog(action);
    f.group(
        header: tr('内置 Tailscale'),
        footer: tr('没有安装 Tailscale 应用的设备可以用它加入你的 tailnet。两台设备都在同一个 tailnet 时，按 ID 连接会自动经 tailnet 直连，不需要中继。无需管理员权限，不会添加虚拟网卡。'),
        locked: locked,
        rows: () {
          f.toggle('tailnetOn', tr('使用内置 Tailscale'), t.enabled,
              (v) => t.setEnabled(v == true));
          if (!t.enabled) return;
          switch (t.state) {
            case 'running':
              final where = [
                if (t.tailnet.isNotEmpty) t.tailnet,
                if (t.ips.isNotEmpty) tr('本机 {0}', [t.ips.first]),
                tr('{0} 台设备在线', [t.peersOnline]),
              ].join(' · ');
              f.buttons(tr('已连接'),
                  [f.button('tailnetLogout', tr('退出登录'), run(t.logout))],
                  desc: where);
            case 'needs_login':
              f.buttons(
                  tr('尚未登录'),
                  [
                    if (t.canUseVaultKey)
                      f.button('tailnetVault', tr('使用保险箱里的密钥'),
                          run(t.loginVault)),
                    f.button('tailnetKey', tr('使用授权密钥'), run(t.loginKey)),
                    f.button('tailnetWeb', tr('网页登录'), run(t.loginWeb),
                        primary: true),
                  ],
                  desc: tr('登录你的 Tailscale 账号，把本机加入 tailnet。'));
            case 'error':
              f.buttons(tr('启动失败'),
                  [f.button('tailnetRetry', tr('重试'), run(t.loginWeb))],
                  desc: t.error);
            default:
              f.buttons(tr('正在启动…'), const [], muted: true);
          }
        });
  }
}
