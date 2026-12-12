// macOS: 设置 as a native preferences window (MdSettingsWindow in
// custom/macos/md_shell.swift). Flutter describes the current tab as a form
// (groups of toggle / select / button / field / keys rows) and runs what the
// window reports; dialogs the actions open still show in the main window.
import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show MyTheme, gFFI, showToast, translate;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;

import '../account.dart' show mdLogOut;
import '../account/md_login_sheet.dart';
import '../account/profile.dart' show MdProfile, mdPickAvatarFile;
import '../account/profile_ui.dart' show kMdNicknameMax, mdProfileErrorText;
import '../account_devices.dart';
import '../brand.dart';
import '../devices.dart';
import '../devices/device_actions.dart' show mdPeerOnline;
import '../devices/device_groups.dart' show isThisDevice;
import '../i18n/i18n.dart';
import '../native/md_native.dart';
import '../native/md_ui_style.dart';
import '../native/md_shell.dart';
import '../remote/auto_unlock.dart'
    show mdAutoUnlockEnabled, mdAutoUnlockOption, mdSetAutoUnlockEnabled;
import '../remote/quality_presets.dart';
import '../lan/tailnet.dart';
import '../pages/account_page.dart'
    show MdAccountNative, mdAccountNative, mdAccountNativeEvent;
import '../security/vault.dart';
import '../server_config.dart';
import '../update.dart';
import '../updater/update_model.dart';
import '../wake/wake_model.dart';
import '../wallpaper/wallpaper_service.dart';
import '../widgets/md_dialog.dart' show showMdConfirm, showMdTextInput;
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
typedef _SettingsData = Map<String, Object?>;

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
  static bool get _macLayout => Platform.isMacOS && MdShell.swiftUIPages;
  static bool get _windowsSettingsEnabled =>
      Platform.isWindows &&
      available &&
      !bind.isDisableSettings() &&
      !bind.isIncomingOnly();
  static bool get _accountAvailable =>
      (_macLayout || _windowsSettingsEnabled) && !bind.isDisableAccount();
  static int _page = 0;
  static String _version = '';
  static bool _windowsAvatarBusy = false;
  static ({String username, String token})? _accountScope;
  static final _accountSubscriptions = <StreamSubscription<String>>[];
  static Iterable<MdSettingsTab> get _tabs => [
        if (_accountAvailable) MdSettingsTab.account,
        for (final t in MdSettingsTab.values)
          if (t != MdSettingsTab.account) t,
      ];
  static String? _sent;
  static Map<String, _Handler> _handlers = const {};
  static List<Listenable> get _sources => [
        MdUiStyle.instance,
    MdSettings.instance,
    MdServerSettings.instance,
    MdWakeAgent.instance,
    MdWallpapers.instance,
    MdVault.instance,
    MdTailnet.instance,
    if (_macLayout || Platform.isWindows) ...[
      MdUpdateModel.instance,
      MdAccountNative.instance,
      MdDevices.instance,
    ],
  ];

  /// Shows the window on [tab]; [context] is the main window's, used for
  /// the dialogs that actions open.
  /// Returns false when the window could not be shown (fall back).
  static Future<bool> open(BuildContext context, MdSettingsTab tab) async {
    if (!available || !context.mounted || !_tabs.contains(tab)) return false;
    if (!_open || _tab != tab || !identical(_context, context)) _page++;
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
      if (_macLayout || Platform.isWindows) {
        unawaited(_readVersion());
        final user = gFFI.userModel;
        for (final field in [user.userName, user.displayName, user.avatar]) {
          _accountSubscriptions.add(field.listen((_) {
            if (_tab == MdSettingsTab.account) _changed();
          }));
        }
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
    if (_tab == MdSettingsTab.account && !_accountAvailable) {
      _tab = MdSettingsTab.general;
      _page++;
    }
    _enterAccount();
    final form = _build();
    if (_macLayout) {
      switch (_tab) {
        case MdSettingsTab.general:
          _macGeneral(form);
        case MdSettingsTab.security:
          _macSecurity(form);
        case MdSettingsTab.keyboard:
          _macKeyboard(form);
        case MdSettingsTab.network:
          _macNetwork(form);
        case MdSettingsTab.account:
          break;
      }
      _blockMacLockedActions(form);
    } else if (_windowsSettingsEnabled && _tab == MdSettingsTab.general) {
      _windowsGeneral(form);
    }
    if (_tab == MdSettingsTab.network && (_macLayout || Platform.isWindows)) {
      _networkDetails(form);
    }
    _handlers = form.handlers;
    final state = {
      'title': tr('设置'),
      if (_macLayout) 'back': _macLabel('返回', '返回', 'Back'),
      'tab': _tab.name,
      'tabs': [
        for (final t in _tabs)
          {'id': t.name, 'label': t.label, 'symbol': _tabSymbol(t)},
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
    _page++;
    _context = null;
    _handlers = const {};
    MdShell.onSettingsEvent = null;
    _accountScope = null;
    for (final subscription in _accountSubscriptions) {
      unawaited(subscription.cancel());
    }
    _accountSubscriptions.clear();
    MdSettings.instance.lock();
  }

  static bool _pageIsCurrent(int page) =>
      _open && page == _page && (!Platform.isWindows || available);

  static Future<void> _onEvent(String? id, Object? value) async {
    if (!_open) return;
    switch (id) {
      case '_closed':
        _close();
        return;
      case '_tab':
        final next = _tabs
            .firstWhere((t) => t.name == value, orElse: () => _tab);
        if (next != _tab) _page++;
        _tab = next;
        _send('settingsUpdate');
        return;
    }
    final run = _handlers[id];
    final context = _context;
    final page = _page;
    if (run == null || context == null || !context.mounted) return;
    // Same rule as mdRemoteConfigGuard around the Flutter sheet.
    if (await mdRemoteBlocked()) return;
    if (!_pageIsCurrent(page) || !context.mounted || !_handlers.containsKey(id)) {
      return;
    }
    try {
      await run(value);
    } catch (_) {
      if (!_macLayout &&
          !(Platform.isWindows &&
              const ['appearance', 'uiStyle', 'defaultQuality', 'defaultFps'].contains(id))) {
        rethrow;
      }
      if (_pageIsCurrent(page)) showToast(tr('设置保存失败，请重试。'));
    }
    if (!_pageIsCurrent(page)) {
      if (id == '_unlock' || id == 'pin') MdSettings.instance.lock();
      return;
    }
    _send('settingsUpdate');
  }

  /// Bring the main window forward for dialogs that use its Flutter context.
  static Future<void> _dialog(
      Future<void> Function(BuildContext context) run,
      {bool keepSettingsFocus = false}) async {
    final context = _context;
    if (context == null || !context.mounted) return;
    final page = _page;
    if (!keepSettingsFocus || !Platform.isMacOS) {
      await mdNativeCall('mainWindowFront');
    }
    if (context.mounted && _pageIsCurrent(page)) {
      await run(context);
    }
  }

  static String _tabSymbol(MdSettingsTab t) => const [
        'gearshape',
        'lock',
        'keyboard',
        'network',
        'person.crop.circle',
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
      case MdSettingsTab.account:
        _account(form);
    }
    return form;
  }

  static String _macLabel(String simplified, String traditional, String en) =>
      switch (MdI18n.current) {
        MdLang.zhCN => simplified,
        MdLang.zhTW => traditional,
        MdLang.en => en,
      };

  static List<_SettingsData> _groupRows(_SettingsData group) =>
      (group['rows'] as List).cast<_SettingsData>();

  static String _controlId(Object? value) {
    if (value is! String) return '';
    if (value.startsWith('nativeGeneral:')) {
      return value.substring('nativeGeneral:'.length);
    }
    if (value.startsWith('nativeSecurity:') ||
        value.startsWith('nativeKeyboard:') ||
        value.startsWith('nativeNetwork:')) {
      return value.substring(value.indexOf(':', value.indexOf(':') + 1) + 1);
    }
    return value;
  }

  static String _rowId(_SettingsData row) {
    final buttons = row['buttons'] as List?;
    return _controlId(row['id'] ??
        (buttons == null || buttons.isEmpty ? null : buttons.first['id']));
  }

  static _SettingsData _placeMacGroup(
    _SettingsData group,
    String id,
    int column, {
    String? header,
  }) =>
      {
        ...group,
        'layoutId': id,
        'column': column,
        if (header != null) 'header': header,
      };

  static Future<void> _readVersion() async {
    if (_version.isNotEmpty) return;
    try {
      _version = await bind.mainGetVersion();
      if (_open) _changed();
    } catch (_) {
      debugPrint('Settings version unavailable');
    }
  }

  static void _styleSelector(_Form form) {
    final styles = MdUiStyle.instance;
    final selected = styles.selected;
    if (selected == null) return;
    form.select<String>('uiStyle', tr('界面风格'), selected,
        styles.options.toList(), styles.select);
  }

  static void _macGeneral(_Form form) {
    final settings = MdSettings.instance;
    form.group(rows: () {
      _styleSelector(form);
      form.select('appearance', tr('外观'), settings.theme, [
        (MdThemeMode.system, _macLabel('跟随系统', '跟隨系統', 'Follow System')),
        (MdThemeMode.light, tr('浅色')),
        (MdThemeMode.dark, _macLabel('深色', '深色', 'Dark')),
      ], (mode) async {
        await settings.setTheme(mode);
        if (settings.theme != mode) {
          throw StateError('Could not save the appearance preference');
        }
      });
      if (settings.isLocked(kCommConfKeyTheme)) {
        _disableMacControl(form, form._rows!.last);
      }
    });
    final rows = form.groups.expand(_groupRows).toList();
    final wakeGroup = form.groups.firstWhere(
        (group) => _groupRows(group).any((row) => _rowId(row) == 'wakeAgent'));
    if (mdWakeAgentStatus() case final String status) {
      _groupRows(wakeGroup).first['desc'] = status;
      wakeGroup.remove('footer');
    }
    final controlled = rows.where((row) =>
        const ['dragOverlay', 'wallpaper'].contains(_rowId(row)));
    final startup = rows.where((row) => !const [
          'dragOverlay',
          'wallpaper',
          'idlePause',
          'wakeAgent',
          'wakeSetup',
        ].contains(_rowId(row)));
    for (final row in startup) {
      switch (_rowId(row)) {
        case 'service':
          row['desc'] = _macLabel(
              '锁屏或未登录时也能接受远程协助',
              '鎖定螢幕或未登入時也能接受遠端協助',
              'Accept remote assistance while locked or signed out');
        case 'awakeOut':
          if (row.remove('desc') case final String help) row['help'] = help;
      }
    }
    final idle = rows.firstWhere((row) => _rowId(row) == 'idlePause');
    idle['segmentWidth'] = 300;
    idle['help'] = idle['desc'];
    idle['desc'] = _macLabel('长时间没有操作时暂停画面，省流量',
        '長時間沒有操作時暫停畫面，節省流量', 'Pause the display when idle to save data');
    final choices = settings.idlePauseChoices;
    if (choices.length == (idle['options'] as List).length) {
      idle['options'] = [
        for (final minutes in choices)
          minutes == 0
              ? tr('从不')
              : _macLabel('$minutes 分钟', '$minutes 分鐘', '$minutes min'),
      ];
    }
    form.groups
      ..clear()
      ..add(_placeMacGroup({'rows': startup.toList()}, 'startup', 0,
          header: _macLabel('启动与后台', '啟動與背景', 'Startup and background')))
      ..add(_placeMacGroup({'rows': controlled.toList()}, 'controlled', 0,
          header: _macLabel('被控时', '被控時', 'While being controlled')));
    form.group(
      header: _macLabel('远控画面', '遠端畫面', 'Remote display'),
      rows: () {
        _videoDefaults(form);
        form._rows!.add(idle);
      },
    );
    form.groups[2] = _placeMacGroup(form.groups[2], 'display', 1);
    form.groups.add(_placeMacGroup(wakeGroup, 'wake', 1));
    _appendUpdateGroup(form);
  }

  static void _windowsGeneral(_Form form) {
    final settings = MdSettings.instance;
    for (final group in form.groups) {
      for (final row in _groupRows(group)) {
        switch (_rowId(row)) {
          case 'service':
            row['title'] = tr('开机自启动');
            row['desc'] = _macLabel(
                '锁屏或未登录时也能接受远程协助',
                '鎖定螢幕或未登入時也能接受遠端協助',
                'Accept remote assistance while locked or signed out');
          case 'awakeIn':
            row['title'] = _macLabel('被控时保持这台电脑唤醒',
                '被控時保持這台電腦喚醒', 'Stay awake while being controlled');
            row['desc'] = _macLabel('有人远程协助本机时，屏幕不熄灭、不睡眠',
                '有人遠端協助本機時，螢幕不熄滅、不睡眠',
                'Keep the screen and computer awake during remote assistance');
          case 'awakeOut':
            row['help'] = row.remove('desc');
          case 'closeWindow':
            row['options'] = [
              _macLabel('隐藏到菜单栏', '隱藏到選單列', 'Hide to tray'),
              tr('退出主程序'),
            ];
          case 'dragOverlay':
            row['title'] = _macLabel('拖拽文件时显示发送浮窗',
                '拖曳檔案時顯示傳送浮窗', 'Show the drop target when dragging files');
            row['desc'] = _macLabel('可在被控时向主控端发送文件', '可在被控時向主控端傳送檔案',
                'Send files to the controller while being assisted');
          case 'wallpaper':
            row['title'] = _macLabel('隐藏桌面壁纸', '隱藏桌布', 'Hide desktop wallpaper');
            row['desc'] = _macLabel('暂时换成纯色背景，画面更流畅，结束后恢复',
                '暫時換成純色背景，畫面更流暢，結束後恢復',
                'Use a solid background while being controlled');
          case 'idlePause':
            row['segmentWidth'] = 300;
            row['segmentHeight'] = 32;
            row['help'] = row['desc'];
            row['desc'] = _macLabel('长时间没有操作时暂停画面，省流量',
                '長時間沒有操作時暫停畫面，節省流量', 'Pause the display when idle to save data');
            row['options'] = [
              for (final n in settings.idlePauseChoices)
                n == 0 ? tr('从不') : _macLabel('$n 分钟', '$n 分鐘', '$n min'),
            ];
          case 'wakeAgent':
            if (group.remove('footer') case final String status) {
              row['desc'] = status;
            }
          case 'wakeSetup':
            row['desc'] = _macLabel('检查这台电脑能否被远程开机，并一键修复',
                '檢查這台電腦能否被遠端開機，並一鍵修復',
                'Check whether this computer can be woken remotely');
        }
      }
    }
    form.group(rows: () => _videoDefaults(form));
    form.groups.insert(0, form.groups.removeLast());
    form.group(rows: () {
      final mode = MdThemeMode.values.byName(MyTheme.getThemeModePreference().name);
      _styleSelector(form);
      form.select('appearance', tr('外观'), mode, [
        (MdThemeMode.system, _macLabel('跟随系统', '跟隨系統', 'Follow System')),
        (MdThemeMode.light, tr('浅色')),
        (MdThemeMode.dark, _macLabel('深色', '深色', 'Dark')),
      ], (mode) async {
        if (!_windowsSettingsEnabled) return;
        await settings.setTheme(mode);
        if (settings.theme != mode) {
          await MyTheme.changeDarkMode(ThemeMode.values.byName(settings.theme.name));
          throw StateError('Could not save the appearance preference');
        }
        if (await MdShell.syncAppearance() != true) {
          debugPrint('WinUI did not apply the saved appearance');
        }
      });
      if (settings.isLocked(kCommConfKeyTheme)) {
        final row = form._rows!.last;
        row['enabled'] = false;
        form.handlers.remove('appearance');
      }
    });
    _appendUpdateGroup(form);
  }

  static void _videoDefaults(_Form form) {
    final settings = MdSettings.instance;
    final quality = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
    final ratio = bind.mainGetUserDefaultOption(key: MdSettings.qualityRatioKey);
    final current = MdQualityPreset.selection(quality, int.tryParse(ratio));
    final choices = [
      for (final preset in MdQualityPreset.values)
        (preset.option, preset.label, preset.subtitle),
    ];
    final qualityFixed = settings.isLocked(kOptionImageQuality);
    final ratioFixed = settings.isLocked(MdSettings.qualityRatioKey);
    form.select(
      'defaultQuality',
      _macLabel('默认画质', '預設畫質', 'Default quality'),
      current,
      [for (final (choice, label, _) in choices) (choice, label)],
      (choice) async {
        if (Platform.isWindows && !_windowsSettingsEnabled) return;
        await settings.setDefaultQuality(choice.$1, choice.$2);
      },
      desc: choices.any((entry) => entry.$1 == current)
          ? _macLabel('码率跟着画质走', '位元率跟著畫質走', 'Bitrate follows quality')
          : quality == kRemoteImageQualityBest
              ? translate('Good image quality')
              : '${tr('自定义')} ($ratio%)',
    );
    form._rows!.last.addAll({
      'segmentWidth': 300,
      'segmentHeight': 44,
      'subtitles': [for (final (_, _, subtitle) in choices) subtitle],
      'disabledOptions': [
        for (final (index, (choice, _, _)) in choices.indexed)
          if ((qualityFixed && choice.$1 != quality) ||
              (ratioFixed && choice.$2 != null && '${choice.$2}' != ratio))
            index,
      ],
      'help': _macLabel(
          '码率为参考值，实际取决于分辨率、编码器和连接。',
          '位元率為參考值，實際取決於解析度、編碼器和連線。',
          'Bitrates are estimates. Actual bitrate depends on resolution, codec and connection.'),
    });

    const fpsChoices = [30, 60, 90, 144];
    final savedFps =
        bind.mainGetUserDefaultOption(key: MdSettings.frameRateKey);
    final fps = int.tryParse(savedFps) ?? 0;
    form.select(
      'defaultFps',
      _macLabel('默认帧率', '預設幀率', 'Default frame rate'),
      fps,
      [for (final choice in fpsChoices) (choice, '$choice')],
      (fps) async {
        if (Platform.isWindows && !_windowsSettingsEnabled) return;
        await settings.setDefaultFrameRate(fps);
      },
      desc: !fpsChoices.contains(fps) && savedFps.isNotEmpty
          ? _macLabel('已保存 $savedFps 帧', '已儲存 $savedFps 幀', 'Saved: $savedFps fps')
          : null,
    );
    form._rows!.last.addAll({
      'segmentWidth': 220,
      'segmentHeight': 34,
      'help': _macLabel(
          '新会话优先使用此帧率，对端、解码性能和连接可能限制实际帧率。',
          '新工作階段優先使用此幀率，對端、解碼效能和連線可能限制實際幀率。',
          'New sessions prefer this frame rate. The peer, decoder and connection can limit it.'),
    });
    if (settings.isLocked(MdSettings.frameRateKey)) {
      _disableMacControl(form, form._rows!.last);
    }
  }

  static void _appendUpdateGroup(_Form form) {
    final update = MdUpdateModel.instance;
    final version =
        update.currentVersion.isNotEmpty ? update.currentVersion : _version;
    form.groups.add(_placeMacGroup({
      'rows': [
        if (version.isNotEmpty)
          {
            't': 'info',
            'title': _macLabel('当前版本', '目前版本', 'Current version'),
            'value': version,
            if (update.phase == MdUpdatePhase.upToDate)
              'badge': tr('已是最新版本'),
          },
        {
          't': 'button',
          'title': tr('检查更新'),
          'buttons': [
            form.button('checkUpdate', _macLabel('立即检查', '立即檢查', 'Check now'),
                (_) => _dialog((context) async {
                      if (!Platform.isWindows || _windowsSettingsEnabled) {
                        await showMdCheckUpdate(context);
                      }
                    })),
          ],
        },
      ],
    }, 'updates', 1,
        header: _macLabel('关于与更新', '關於與更新', 'About and updates')));
  }

  static void _macSecurity(_Form form) {
    final slots = <String, _SettingsData>{};
    for (final group in form.groups) {
      final rows = _groupRows(group);
      if (rows.isEmpty) continue;
      final first = _rowId(rows.first);
      switch (first) {
        case 'sameAccount':
          slots['sameAccount'] = _placeMacGroup(group, 'sameAccount', 0,
              header: _macLabel('同账号设备', '同帳號裝置', 'Devices on this account'));
        case 'approve':
          for (final row in rows) {
            if (_rowId(row) == 'tempLength') row['segmentWidth'] = 180;
          }
          slots['verification'] = _placeMacGroup(group, 'verification', 0,
              header: _macLabel('连接本设备', '連線本裝置', 'Connecting to this device'));
        case 'keyboard':
          slots['permissions'] =
              _placeMacGroup({...group, 'grid': true}, 'permissions', 1);
        case _ when first.startsWith('vault'):
          slots['vault'] = _placeMacGroup(group, 'vault', 0);
        default:
          final protection = slots['protection'];
          slots['protection'] = _placeMacGroup({
            'rows': [
              if (protection != null) ..._groupRows(protection),
              ...rows,
            ],
            if (group['locked'] == true || protection?['locked'] == true)
              'locked': true,
          }, 'protection', 1,
              header: _macLabel('其他保护', '其他防護', 'Other protections'));
      }
    }
    form.groups
      ..clear()
      ..addAll([
        for (final id in [
          'vault', 'sameAccount', 'verification', 'permissions', 'protection'
        ])
          if (slots[id] case final group?) group,
      ]);
    const options = {
      'keyboard': kOptionEnableKeyboard,
      'clipboard': kOptionEnableClipboard,
      'files': kOptionEnableFileTransfer,
      'audio': kOptionEnableAudio,
      'camera': kOptionEnableCamera,
      'terminal': kOptionEnableTerminal,
      'tunnel': kOptionEnableTunnel,
      'restart': kOptionEnableRemoteRestart,
      'record': kOptionEnableRecordSession,
      'privacy': kOptionEnablePrivacyMode,
      'sameAccount': MdSettings.sameAccountKey,
      'autoUnlock': mdAutoUnlockOption,
      'remotePower': MdSettings.remotePowerKey,
      'approve': kOptionApproveMode,
      'verify': kOptionVerificationMethod,
      'tempLength': MdSettings.temporaryPasswordLengthKey,
      'virtualDisplay': MdSettings.virtualDisplayKey,
      'whitelist': kOptionWhitelist,
      'pin': MdSettings.unlockPinKey,
    };
    final writable = !bind.isDisableSettings() &&
        !bind.isOutgoingOnly() &&
        bind.mainGetBuildinOption(key: kOptionHideSecuritySetting) != 'Y';
    for (final row in form.groups.expand(_groupRows)) {
      for (final control in (row['buttons'] as List?)?.cast<_SettingsData>() ??
          [row]) {
        final id = control['id'];
        final key = options[id];
        if (id is String && _controlId(id) == id &&
            (!writable || (key != null && MdSettings.instance.isLocked(key)))) {
          _disableMacControl(form, control);
        }
      }
    }
  }

  static void _macKeyboard(_Form form) {
    for (var i = 0; i < form.groups.length; i++) {
      final group = form.groups[i];
      final rows = _groupRows(group);
      if (rows.isEmpty) continue;
      final first = rows.first;
      switch (_rowId(first)) {
        case 'shortcuts':
          final footer = group['footer'];
          if (first['value'] == true && footer is String) {
            first['desc'] = footer;
            group.remove('footer');
          }
          form.groups[i] = _placeMacGroup(group, 'shortcuts', 0);
        case 'keyboardMode':
          first['segmentWidth'] = 270;
          group['footer'] = first.remove('desc');
          form.groups[i] = _placeMacGroup(group, 'keyboardMode', 1);
        default:
          if (group['action'] case final _SettingsData action) {
            action['label'] = tr('添加');
          }
          form.groups[i] = _placeMacGroup(group, 'localShortcuts', 1);
      }
    }
  }

  static void _macNetwork(_Form form) {
    const fieldOptions = {
      'relay': 'relay-server',
      'relayKey': 'md-relay-key',
      'idServer': 'custom-rendezvous-server',
      'key': 'key',
      'api': 'api-server',
    };
    final s = MdSettings.instance;
    final writable = !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideNetworkSetting) != 'Y';
    final serversWritable = writable &&
        bind.mainGetBuildinOption(key: kOptionHideServerSetting) != 'Y';
    final directWritable = writable &&
        !bind.isOutgoingOnly() &&
        bind.mainGetBuildinOption(key: kOptionHideSecuritySetting) != 'Y';
    for (var i = 0; i < form.groups.length; i++) {
      final group = form.groups[i];
      final rows = _groupRows(group);
      if (rows.isEmpty) continue;
      if (s.networkLocked) group['locked'] = true;
      if (group['action'] case final _SettingsData action) {
        if (!writable) _disableMacControl(form, action);
        if (_controlId(action['id']) == 'relayGuide') {
          action['allowWhileLocked'] = true;
        }
      }
      for (final row in rows) {
        for (final control in (row['buttons'] as List?)?.cast<_SettingsData>() ??
            [row]) {
          final enabled = writable && switch (_controlId(control['id'])) {
            'test' || 'sync' || 'save' => serversWritable,
            'proxy' || 'clearProxy' => !s.isLocked(MdSettings.proxyKey),
            'ipDirect' => directWritable && !s.isLocked(MdSettings.ipDirectKey),
            'directAccess' => directWritable && !s.isLocked(kOptionDirectServer),
            'tailnetOn' => !bind.mainIsOptionFixed(key: MdTailnet.optionEnabled),
            _ => true,
          };
          if (!enabled) _disableMacControl(form, control);
        }
      }
      switch (_rowId(rows.first)) {
        case 'relay':
        case 'idServer':
          final id = _rowId(rows.first);
          for (final row in rows) {
            if (row['t'] != 'field') {
              row['actionsFooter'] = true;
              continue;
            }
            final option = fieldOptions[_rowId(row)];
            if (!serversWritable || MdServerSettings.instance.local == null ||
                (option != null && bind.mainIsOptionFixed(key: option))) {
              row['enabled'] = false;
            }
            // Readbacks can replace the config object while the user is typing.
            row['rev'] = Object.hash(row['value'], row['enabled']).toString();
          }
          form.groups[i] = _placeMacGroup(group, id, 0);
        case 'tailnetOn':
          form.groups[i] = _placeMacGroup(group, 'tailnet', 1);
        default:
          form.groups[i] = _placeMacGroup({
            ...group,
            'rows': [
              ...rows.where((row) => _rowId(row) != 'copyFingerprint'),
              ...rows.where((row) => _rowId(row) == 'copyFingerprint'),
            ],
          }, 'connections', 1, header: tr('连接方式'));
      }
    }
  }

  static void _networkDetails(_Form form) {
    final tailnet = MdTailnet.instance;
    final info = MdSettings.instance.ipDirectInfo;
    for (final group in form.groups) {
      final rows = _groupRows(group);
      if (rows.isEmpty) continue;
      if (_rowId(rows.first) == 'tailnetOn' &&
          _rowId(rows.last) == 'tailnetLogout' &&
          tailnet.enabled && tailnet.state == 'running' &&
          tailnet.ips.isNotEmpty) {
        rows.last['desc'] = tailnet.tailnet;
        group['rows'] = [
          rows.first,
          {
            't': 'info',
            'title': _macLabel('本机 IP', '本機 IP', 'Local IP'),
            'value': tailnet.ips.first,
            'badge': tr('{0} 台设备在线', [tailnet.peersOnline]),
          },
          ...rows.skip(1),
        ];
      }
      if (info != null) {
        for (final row in rows) {
          if (_rowId(row) != 'copyFingerprint') continue;
          row['value'] = info.fingerprint;
          row['desc'] = mdIpDirectInfoText(info).split('\n').last;
        }
      }
    }
  }

  static void _disableMacControl(_Form form, _SettingsData control) {
    control['enabled'] = false;
    form.handlers.remove(control['id']);
  }

  static void _blockMacLockedActions(_Form form) {
    for (final group in form.groups) {
      if (group['locked'] != true) continue;
      final action = group['action'] as Map?;
      if (action?['allowWhileLocked'] != true) {
        form.handlers.remove(action?['id']);
      }
      for (final row in _groupRows(group)) {
        if (row['allowWhileLocked'] == true) continue;
        form.handlers.remove(row['id']);
        for (final button in (row['buttons'] as List?) ?? const []) {
          form.handlers.remove(button['id']);
        }
      }
    }
  }

  static ({String username, String token})? _liveAccount() {
    if (!_accountAvailable) return null;
    final username = gFFI.userModel.userName.value;
    final token = bind.mainGetLocalOption(key: 'access_token');
    return username.isEmpty || token.isEmpty
        ? null
        : (username: username, token: token);
  }

  static void _enterAccount() {
    final scope = _tab == MdSettingsTab.account ? _liveAccount() : null;
    if (scope == _accountScope) return;
    _accountScope = scope;
    _page++;
    if (scope != null) MdAccountNative.instance.enter(scope.username);
  }

  static void _account(_Form form) {
    final scope = _accountScope;
    final page = _page;
    final context = _context;
    bool active() =>
        context?.mounted == true &&
        _pageIsCurrent(page) &&
        _accountAvailable &&
        scope == _liveAccount();
    Future<bool> blocked() async =>
        !active() || await mdRemoteBlocked() || !active();
    // WinUI echoes the action ID, so queued clicks must identify the rendered account.
    String actionId(String id) => Platform.isWindows ? '$id:$page' : id;

    if (scope == null) {
      form.group(rows: () {
        form.buttons(tr('请先登录账号。'), [
          form.button(
            actionId('accountLogin'),
            tr('登录'),
            (_) => _dialog((_) async {
              if (active()) await mdLogin();
            }),
            primary: true,
          ),
        ]);
      });
      return;
    }

    _Handler accountAction(String id, [Object? value]) => (_) async {
          Future<void> run(BuildContext context) async {
            if (Platform.isWindows &&
                const ['avatar', 'nickname', 'signOut'].contains(id)) {
              await _runWindowsAccountEdit(context, id, value, scope.username,
                  active, blocked);
              return;
            }
            await mdAccountNativeEvent(context, id, value, blocked);
          }
          if (id == 'retry') {
            if (context != null && context.mounted) await run(context);
          } else {
            await _dialog(run);
          }
        };

    final account = mdAccountNative(scope.username, const []);
    final busy = account['busy'] == true || _windowsAvatarBusy;
    final security = (account['sections'] as List).first as _SettingsData;
    final password = _groupRows(security).first;
    final peers = [
      for (final peer in MdDevices.instance.accountPeers)
        {
          't': 'device',
          'title': mdDisplayName(peer),
          'symbol': mdPlatformSymbol(peer),
          if (isThisDevice(peer)) 'tag': tr('本机'),
          'desc': [
            mdAccountDeviceSpecs[peer.id]?.osVersion ?? peer.platform,
            mdAccountDeviceSpecs[peer.id]?.version ?? '',
          ].where((text) => text.isNotEmpty).join(' · '),
          'online': mdPeerOnline(peer),
        },
    ];
    int rank(_SettingsData row) =>
        row.containsKey('tag') ? 0 : (row['online'] == true ? 1 : 2);
    peers.sort((a, b) => rank(a).compareTo(rank(b)));
    form.groups.addAll([
      _placeMacGroup({
        'rows': [
          {
            't': 'profile',
            if (account['avatar'] != null) 'avatar': gFFI.userModel.avatar.value,
            'initial': account['initial'],
            'title': account['name'],
            'desc': account['handle'],
            'busy': busy,
            'nickname': form.button(
                actionId('accountNickname'),
                account['nameTip'] as String,
                accountAction('nickname')),
            if (account['retry'] case final String retry)
              'retry': form.button(
                  actionId('accountRetry'), retry, accountAction('retry')),
            'buttons': [
              form.button(
                  actionId('accountAvatar'), account['avatarTip'] as String,
                  busy ? null : accountAction('avatar', 0)),
              if (account['avatarMenu'] != null)
                form.button(actionId('accountRemoveAvatar'), tr('移除头像'),
                    busy ? null : accountAction('avatar', 1)),
            ],
            'signOut': form.button(
                actionId('accountSignOut'), account['signOut'] as String,
                accountAction('signOut')),
          },
        ],
      }, 'profile', 0),
      _placeMacGroup({
        'header': security['title'],
        'rows': [
          {
            't': 'button',
            'title': password['label'],
            'desc': tr('请在网页账号中心修改密码。'),
            'buttons': [
              {
                ...form.button(actionId('accountPassword'), password['value'] as String,
                    accountAction('row', password['id'])),
                'link': true,
              },
            ],
          },
        ],
      }, 'accountSecurity', 0),
      _placeMacGroup({
        'header': tr('我的设备'),
        'rows': [
          if (peers.isEmpty)
            {'title': tr('暂无账号设备'), 'muted': true},
          for (final row in peers)
            {...row, 'status': tr(row['online'] == true ? '在线' : '离线')},
        ],
      }, 'accountDevices', 1),
    ]);
  }

  static Future<void> _runWindowsAccountEdit(
    BuildContext context,
    String id,
    Object? value,
    String username,
    bool Function() active,
    Future<bool> Function() blocked,
  ) async {
    if (!active()) return;
    try {
      switch (id) {
        case 'signOut':
          final confirm = await showMdConfirm(context,
              title: translate('logout_tip'),
              message: '',
              confirmLabel: tr('退出登录'));
          if (confirm && !await blocked()) await mdLogOut();
        case 'nickname':
          final current = gFFI.userModel.displayName.value.trim();
          final initial = current == username ? '' : current;
          final name = await showMdTextInput(context,
              title: tr('修改昵称'),
              initial: initial,
              hint: username,
              helper: tr('留空则显示用户名'));
          if (name == null || name == initial || await blocked()) return;
          if (name.characters.length > kMdNicknameMax) {
            showToast(tr('昵称最多 {0} 个字', [kMdNicknameMax]));
            return;
          }
          await MdProfile.setNickname(name);
          if (active()) {
            showToast(name.isEmpty ? tr('已恢复为用户名') : tr('昵称已更新'));
          }
        case 'avatar':
          if (_windowsAvatarBusy) return;
          final remove = value == 1;
          if (remove &&
              !await showMdConfirm(context,
                  title: tr('移除头像'), message: tr('移除后将显示昵称的首字。'))) {
            return;
          }
          if (!active()) return;
          final bytes = remove ? null : await mdPickAvatarFile();
          if ((!remove && bytes == null) ||
              await blocked() ||
              _windowsAvatarBusy) {
            return;
          }
          _windowsAvatarBusy = true;
          _changed();
          try {
            if (!active()) return;
            if (remove) {
              await MdProfile.removeAvatar();
            } else if (bytes != null) {
              await MdProfile.setAvatar(bytes);
            }
            if (active()) showToast(tr(remove ? '已移除头像' : '头像已更新'));
          } finally {
            _windowsAvatarBusy = false;
            _changed();
          }
      }
    } catch (error) {
      if (active()) showToast(mdProfileErrorText(error));
    }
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
                    f.button('vaultUnlock', tr('输入口令解锁'),
                        v.busy
                            ? null
                            : (_) => _dialog(v.unlock, keepSettingsFocus: true),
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
