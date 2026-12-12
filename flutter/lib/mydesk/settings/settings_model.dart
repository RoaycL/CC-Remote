import 'dart:convert';

import 'package:back_button_interceptor/back_button_interceptor.dart';
import '../native/md_shell.dart' show MdShellRouteObserver;
import '../security/md_custom_code.dart';
import '../security/md_password_sheets.dart';
import '../security/touch_id.dart';
import '../remote/drag_overlay.dart' show mdDragOverlayKey;
import '../remote/idle_pause.dart';
import '../widgets/md_dialog.dart' show showMdTextInput;
import '../i18n/i18n.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show BuildContext, ThemeMode;
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart'
    show changeUnlockPinDialog, checkUnlockPinDialog;
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/recording_dialog.dart'
    show RecordingResult;
import '../widgets/shortcut_recorder.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_actions.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_utils.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart'
    show setPasswordDialog;
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart'
    show changeSocks5Proxy, shouldShowKeyboardModeSetting;
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';

import 'settings_proxy_macos.dart';
import 'settings_proxy_windows.dart';

enum MdThemeMode { light, dark, system }

enum MdApproveMode { password, click, both }

enum MdVerifyMethod { temporary, permanent, both }

enum MdKeyboardMode { map, translate, legacy }

class MdShortcut {
  final String id;
  final String label;
  final List<String> keys;
  final bool isDefault;

  MdShortcut({
    required this.id,
    required this.label,
    required Iterable<String> keys,
    required this.isDefault,
  }) : keys = List.unmodifiable(keys);
}

class MdSettings extends ChangeNotifier {
  MdSettings._();

  static final MdSettings instance = MdSettings._();

  static const temporaryPasswordLengthKey = 'temporary-password-length';
  static const proxyKey = 'proxy-url';
  static const unlockPinKey = 'unlock-pin';
  static const permanentPasswordKey = 'permanent-password';
  static const sameAccountKey = 'mydesk-allow-same-account';
  static const remotePowerKey = 'mydesk-allow-remote-power';

  /// Encrypted connections by IP address from outside this network link
  /// (custom/lan.rs; the same link always works). Off unless 'Y'.
  static const ipDirectKey = 'md-ip-direct';
  static const _ipDirectInfoKey = 'md-ip-direct-info';

  /// macOS: create a virtual display for remote sessions when the Mac has
  /// no screen (local option, read by the service).
  static const virtualDisplayKey = 'md-virtual-display';

  static const _permissions = {
    kOptionEnableFileTransfer,
    kOptionEnableClipboard,
    kOptionEnableAudio,
    kOptionEnableKeyboard,
    kOptionEnableTerminal,
    kOptionEnableTunnel,
    kOptionEnableCamera,
    kOptionEnableRemoteRestart,
    kOptionEnableRecordSession,
    kOptionEnableBlockInput,
    kOptionEnablePrivacyMode,
  };
  static const _serverKeys = {
    ..._permissions,
    kOptionAccessMode,
    kOptionKeepAwakeDuringIncomingSessions,
    kOptionStopService,
    kOptionApproveMode,
    kOptionVerificationMethod,
    temporaryPasswordLengthKey,
    kOptionDirectServer,
    kOptionDirectAccessPort,
    sameAccountKey,
    remotePowerKey,
    ipDirectKey,
    mdDragOverlayKey,
    kOptionWhitelist,
    kOptionAllowRemoveWallpaper,
  };
  static const _securityKeys = {
    ..._serverKeys,
    permanentPasswordKey,
    unlockPinKey,
    virtualDisplayKey,
  };
  static const _verificationValues = {
    MdVerifyMethod.temporary: kUseTemporaryPassword,
    MdVerifyMethod.permanent: kUsePermanentPassword,
    MdVerifyMethod.both: kUseBothPasswords,
  };
  static const _keycaps = {
    'Cmd': '⌘',
    'Control': '⌃',
    'Option': '⌥',
    'Shift': '⇧',
    'Enter': '↩',
    'Left': '←',
    'Right': '→',
    'Up': '↑',
    'Down': '↓',
  };

  Future<void> _pending = Future.value();
  // One unlock covers security and network; only a client-lock PIN locks them.
  bool _unlocked = false;
  bool _dialogOpen = false;
  bool _installed = false;
  bool _supportsService = false;
  bool _serviceInstalled = false;
  bool _canManageService = false;
  bool _canUseUnlockPin = false;
  bool _hasUnlockPin = false;
  bool _hasPermanentPassword = false;
  bool _watchingVerificationMethod = false;
  bool _keepAwakeOutgoing = true;
  bool _touchIdAvailable = false;
  bool _supportsRemoveWallpaper = false;
  Map<String, String> _options = const {};
  String _lang = '';
  List<MapEntry<String, String>> _langs = const [];
  MdThemeMode _theme = MdThemeMode.system;
  List<MdKeyboardMode> _keyboardModes = const [];
  MdKeyboardMode _keyboardMode = MdKeyboardMode.map;
  List<MdShortcut> _shortcuts = const [];
  List<List<String>> _localShortcuts = const [];
  bool _shortcutsEnabled = false;
  String _proxySummary = '';
  ({String fingerprint, int port})? _ipDirectInfo;

  bool get canManageService => _canManageService;
  bool get serviceInstalled => _serviceInstalled;
  bool get serviceRunning =>
      _supportsService && !_boolOption(kOptionStopService);
  bool get keepAwakeIncoming =>
      _boolOption(kOptionKeepAwakeDuringIncomingSessions);
  bool get keepAwakeOutgoing => _keepAwakeOutgoing;

  static const _previewKey = 'md-check-preview';
  bool get checkPreview => bind.mainGetLocalOption(key: _previewKey) == 'Y';

  Future<void> setCheckPreview(bool on) => _write(_previewKey,
      () async => await bind.mainSetLocalOption(
          key: _previewKey, value: on ? 'Y' : 'N'));

  /// UU 关闭窗口时: 隐藏 (default) or 退出主程序 (macOS/Windows). Read by
  /// onActiveWindowChanged() in common.dart.
  /// UU 开机自启动: only whether the app opens (hidden) at login; the
  /// background service keeps running either way (允许他人远程协助 stops it).
  /// Read by custom/macos_service_recovery.rs and custom/windows_tray.rs.
  static const autoLaunchKey = 'mydesk-auto-launch';
  bool get autoLaunch => bind.mainGetLocalOption(key: autoLaunchKey) != 'N';

  Future<void> setAutoLaunch(bool on) => _write(autoLaunchKey,
      () async => await bind.mainSetLocalOption(
          key: autoLaunchKey, value: on ? '' : 'N'));

  static const closeWindowKey = 'mydesk-close-window';
  bool get closeWindowQuits =>
      bind.mainGetLocalOption(key: closeWindowKey) == 'quit';

  Future<void> setCloseWindowQuits(bool quit) => _write(closeWindowKey,
      () async => await bind.mainSetLocalOption(
          key: closeWindowKey, value: quit ? 'quit' : ''));

  /// UU 被控时拖拽文件显示发送浮窗 (macOS/Windows; on unless 'N').
  bool get dragOverlay => _options[mdDragOverlayKey] != 'N';

  /// UU 启用触控ID保护密码信息 (Macs with Touch ID).
  bool get touchIdAvailable => _touchIdAvailable;
  bool get touchIdProtect => mdTouchIdProtect();

  /// Both turning it on and turning it off need a touch.
  Future<void> setTouchIdProtect(bool on) => _write(mdTouchIdOption, () async {
        final reason = tr(on ? '启用触控ID以保护密码信息' : '关闭触控ID校验功能');
        if (await mdTouchIdVerify(reason) != 'ok') return;
        await bind.mainSetLocalOption(key: mdTouchIdOption, value: on ? 'Y' : 'N');
      });
  String get lang => _lang;
  List<MapEntry<String, String>> get langs => _langs;
  MdThemeMode get theme => _theme;

  bool get _pinLocked =>
      !_unlocked &&
      isDesktop &&
      bind.mainIsInstalled() &&
      _settingsUnlockPin.isNotEmpty;
  bool get securityLocked => _pinLocked;
  bool get networkLocked => _pinLocked;
  bool get allowAssist => serviceRunning;
  MdApproveMode get approveMode => switch (_options[kOptionApproveMode]) {
        'password' => MdApproveMode.password,
        'click' => MdApproveMode.click,
        _ => MdApproveMode.both,
      };
  MdVerifyMethod get verifyMethod =>
      switch (_options[kOptionVerificationMethod]) {
        kUseTemporaryPassword => MdVerifyMethod.temporary,
        kUsePermanentPassword => MdVerifyMethod.permanent,
        _ => MdVerifyMethod.both,
      };
  int get tempPasswordLength {
    final n = int.tryParse(_options[temporaryPasswordLengthKey] ?? '');
    return tempPasswordLengths.contains(n) ? n! : tempPasswordLengths.first;
  }

  List<int> get tempPasswordLengths => const [6, 8, 10];
  bool get hasPermanentPassword => _hasPermanentPassword;
  bool get enableFileTransfer => _permission(kOptionEnableFileTransfer);
  bool get enableClipboard => _permission(kOptionEnableClipboard);
  bool get enableAudio => _permission(kOptionEnableAudio);
  bool get enableKeyboard => _permission(kOptionEnableKeyboard);
  bool get enableTerminal => _permission(kOptionEnableTerminal);
  bool get enableTunnel => _permission(kOptionEnableTunnel);
  bool get enableCamera => _permission(kOptionEnableCamera);
  bool get enableRemoteRestart => _permission(kOptionEnableRemoteRestart);
  bool get enableRecordSession => _permission(kOptionEnableRecordSession);
  bool get enableBlockInput => _permission(kOptionEnableBlockInput);
  bool get enablePrivacyMode => _permission(kOptionEnablePrivacyMode);

  /// 屏蔽本机输入 is Windows only; 防窥模式 where this build has one.
  bool get supportsBlockInput => isWindows;
  bool get supportsPrivacyMode =>
      !isWeb && bind.mainSupportedPrivacyModeImpls() != '[]';

  /// IP 白名单: addresses or CIDR ranges allowed to connect; empty = all.
  List<String> get whitelist => (_options[kOptionWhitelist] ?? '')
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();

  /// 被控时隐藏桌面壁纸 (Windows and Linux; off unless 'Y').
  bool get supportsRemoveWallpaper => _supportsRemoveWallpaper;
  bool get removeWallpaper => _options[kOptionAllowRemoveWallpaper] == 'Y';

  /// 空闲时暂停远控画面: minutes, 0 = off (remote/idle_pause.dart).
  int get idlePause => mdIdlePauseMinutes();
  List<int> get idlePauseChoices => mdIdlePauseChoices;
  bool get hasUnlockPin => _hasUnlockPin;
  bool get canUseUnlockPin => _canUseUnlockPin;
  bool get shortcutsEnabled => _shortcutsEnabled;
  List<MdShortcut> get shortcuts => _shortcuts;

  /// UU 仅控制端响应的快捷键 (macOS): keycaps of each chord.
  List<List<String>> get localShortcuts => _localShortcuts;
  MdKeyboardMode get keyboardMode => _keyboardMode;
  List<MdKeyboardMode> get keyboardModes => _keyboardModes;
  String get proxySummary => _proxySummary;

  /// 同账号设备免验证码、免确认直接连接；未设置时默认开启。
  bool get allowSameAccount => _options[sameAccountKey] != 'N';
  bool get allowRemotePower => _options[remotePowerKey] != 'N';
  bool get directAccess => _boolOption(kOptionDirectServer);
  String get directPort => _options[kOptionDirectAccessPort] ?? '';
  bool get ipDirect => _options[ipDirectKey] == 'Y';

  bool get virtualDisplay =>
      bind.mainGetLocalOption(key: virtualDisplayKey) == 'Y';

  /// This machine's key fingerprint and encrypted listener port (0 while
  /// the listener is not running), shown so the other side can check them.
  ({String fingerprint, int port})? get ipDirectInfo => _ipDirectInfo;

  bool _boolOption(String key) => option2bool(key, _options[key] ?? '');

  bool _permission(String key) => switch (_options[kOptionAccessMode]) {
        'full' => true,
        'view' => false,
        _ => _boolOption(key),
      };

  static bool _hidden(String key) => bind.mainGetBuildinOption(key: key) == 'Y';

  bool get _securitySettingsDisabled =>
      bind.isDisableSettings() || _hidden(kOptionHideSecuritySetting);

  bool get _canReadProxy =>
      isDesktop &&
      !bind.isDisableSettings() &&
      !_hidden(kOptionHideNetworkSetting) &&
      !_hidden(kOptionHideProxySetting);

  bool get canChangePermanentPassword =>
      !isWeb &&
      !bind.isOutgoingOnly() &&
      !_securitySettingsDisabled &&
      !isOptionFixed(permanentPasswordKey) &&
      !isChangePermanentPasswordDisabled();

  String get _settingsUnlockPin =>
      isUnlockPinDisabled() ? '' : bind.mainGetUnlockPin();

  String get _customCodePin =>
      isDesktop && bind.mainIsInstalled() && !_unlocked
          ? _settingsUnlockPin
          : '';

  bool isLocked(String key) {
    if (key == permanentPasswordKey) {
      return !canChangePermanentPassword || _customCodePin.isNotEmpty;
    }
    if (isOptionFixed(key)) return true;
    if (_securityKeys.contains(key)) {
      if (isWeb || bind.isOutgoingOnly()) return true;
      final installed = isDesktop && bind.mainIsInstalled();
      if (key != kOptionStopService && _securitySettingsDisabled) {
        return true;
      }
      if (_pinLocked) return true;
      if (_permissions.contains(key)) {
        final access = bind.mainGetOptionSync(key: kOptionAccessMode);
        return access == 'full' || access == 'view';
      }
      if (key == kOptionStopService) {
        return !isDesktop ||
            (_hidden(kOptionHideStopService) &&
                !mainGetBoolOptionSync(kOptionStopService));
      }
      if (key == unlockPinKey) return !installed || isUnlockPinDisabled();
    }
    if (key == proxyKey) {
      return !_canReadProxy || _pinLocked;
    }
    if (key == kShortcutLocalConfigKey) return bind.isIncomingOnly();
    if (key == kOptionKeyboardMode) return _availableKeyboardModes().isEmpty;
    if (key == kOptionKeepAwakeDuringOutgoingSessions) {
      return bind.isIncomingOnly();
    }
    return false;
  }

  void _requireUnlocked(String key) {
    if (isLocked(key)) throw StateError('Setting is locked: $key');
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _pending.then((_) => operation());
    // Return the failure to the caller and leave the queue ready for retries.
    _pending = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> load() => _serialize(() async {
        if (!_watchingVerificationMethod && !isWeb && !bind.isOutgoingOnly()) {
          gFFI.serverModel.addListener(_onServerModelChanged);
          _watchingVerificationMethod = true;
        }
        await _reload();
      });

  void _onServerModelChanged() {
    final method = bind.mainGetOptionSync(key: kOptionVerificationMethod);
    if (_options[kOptionVerificationMethod] == method) return;
    _options = {..._options, kOptionVerificationMethod: method};
    notifyListeners();
  }

  Future<void> _reload() async {
    final canReadSecurity = !isWeb && !bind.isOutgoingOnly();
    final installed = isDesktop && bind.mainIsInstalled();
    final canUseUnlockPin = installed &&
        canReadSecurity &&
        !_securitySettingsDisabled &&
        !isUnlockPinDisabled();
    final options = <String, String>{
      if (canReadSecurity)
        for (final key in _serverKeys)
          if (key != kOptionVerificationMethod)
            key: bind.mainGetOptionSync(key: key),
    };
    final (rawLanguages, socks, passwordSet) = await (
      bind.mainGetLangs(),
      _canReadProxy ? bind.mainGetSocks() : Future.value(const <String>[]),
      canReadSecurity
          ? bind.mainGetCommon(key: 'permanent-password-set')
          : Future.value(''),
    ).wait;
    // The CC远程 UI is translated into these languages only; offering the
    // other upstream languages would mix languages across the app.
    const supported = {'zh-cn': '简体中文', 'zh-tw': '繁體中文', 'en': 'English'};
    final upstream = <String, String>{
      for (final entry in jsonDecode(rawLanguages) as List)
        entry[0] as String: entry[1] as String,
    };
    final storedLang = bind.mainGetLocalOption(key: kCommConfKeyLang);
    final languageOptions = <String, String>{
      defaultOptionLang as String: tr('跟随系统'),
      for (final e in supported.entries)
        if (upstream.containsKey(e.key)) e.key: e.value,
      // Keep a previously chosen other language selectable.
      if (storedLang.isNotEmpty &&
          storedLang != defaultOptionLang &&
          !supported.containsKey(storedLang) &&
          upstream.containsKey(storedLang))
        storedLang: upstream[storedLang]!,
    };
    final modes = _availableKeyboardModes();
    final storedMode = bind.mainGetUserDefaultOption(key: kOptionKeyboardMode);
    final shortcutConfig = _readShortcutConfig();
    final shortcuts = _readShortcuts(shortcutConfig);
    final ipDirectInfo =
        options[ipDirectKey] == 'Y' ? await _readIpDirectInfo() : null;

    if (_installed != installed) {
      _unlocked = false;
    }
    _installed = installed;
    if (canReadSecurity) {
      options[kOptionVerificationMethod] =
          bind.mainGetOptionSync(key: kOptionVerificationMethod);
    }
    _options = options;
    _ipDirectInfo = ipDirectInfo;
    _supportsService = isDesktop && canReadSecurity;
    _serviceInstalled = installed && bind.mainIsInstalledDaemon(prompt: false);
    _canManageService = _supportsService &&
        (!_hidden(kOptionHideStopService) || !serviceRunning);
    _canUseUnlockPin = canUseUnlockPin;
    _hasUnlockPin = canUseUnlockPin && bind.mainGetUnlockPin().isNotEmpty;
    _hasPermanentPassword = passwordSet == 'true';
    _keepAwakeOutgoing =
        mainGetLocalBoolOptionSync(kOptionKeepAwakeDuringOutgoingSessions);
    _langs = List.unmodifiable(languageOptions.entries);
    final storedLanguage = bind.mainGetLocalOption(key: kCommConfKeyLang);
    _lang = storedLanguage.isEmpty ? defaultOptionLang : storedLanguage;
    _theme = MdThemeMode.values.byName(MyTheme.getThemeModePreference().name);
    _keyboardModes = modes;
    _keyboardMode = modes.firstWhere((mode) => mode.name == storedMode,
        orElse: () => modes.isEmpty ? MdKeyboardMode.map : modes.first);
    _shortcutsEnabled = shortcutConfig['enabled'] == true;
    _shortcuts = shortcuts;
    _touchIdAvailable = await mdTouchIdAvailable();
    _supportsRemoveWallpaper =
        !bind.isOutgoingOnly() && await bind.mainSupportRemoveWallpaper();
    _localShortcuts = List.unmodifiable(_readLocalShortcuts().map(_chordCaps));
    _proxySummary = _formatProxy(socks);
    notifyListeners();
  }

  Future<void> _write(String key, Future<void> Function() write) =>
      _serialize(() async {
        _requireUnlocked(key);
        try {
          await write();
        } finally {
          await _reload();
        }
      });

  Future<void> _setBool(String key, bool value) =>
      _write(key, () async => await mainSetBoolOption(key, value));

  Future<void> setServiceRunning(bool on) =>
      _write(kOptionStopService, () async {
        if (bind.mainIsInstalled() &&
            isMacOS &&
            !await callMainCheckSuperUserPermission()) {
          return;
        }
        _requireUnlocked(kOptionStopService);
        await mainSetBoolOption(kOptionStopService, !on);
      });

  Future<void> setAllowAssist(bool v) => setServiceRunning(v);

  /// For mdResumeServiceOnLaunch: opening the app is not someone changing a
  /// setting, so the client lock (PIN) does not hold it back; an option an
  /// administrator fixed in a custom client still does.
  Future<void> resumeStoppedService() => _serialize(() async {
        if (!_supportsService || isOptionFixed(kOptionStopService)) return;
        try {
          if (bind.mainIsInstalled() &&
              isMacOS &&
              !await callMainCheckSuperUserPermission()) {
            return;
          }
          await mainSetBoolOption(kOptionStopService, false);
        } finally {
          await _reload();
        }
      });

  bool get canInstallService =>
      canManageService &&
      !serviceInstalled &&
      !bind.isDisableInstallation() &&
      (isWindows || (isMacOS && _installed));

  Future<void> installService() => _serialize(() async {
        if (!canInstallService) return;
        _requireUnlocked(kOptionStopService);
        if (isMacOS) {
          bind.mainIsInstalledDaemon(prompt: true);
        } else if (bind.mainIsInstalled()) {
          await mainSetBoolOption(kOptionStopService, false);
        } else {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
        }
        await _reload();
      });

  Future<void> setDragOverlay(bool v) => _write(mdDragOverlayKey,
      () async => await bind.mainSetOption(key: mdDragOverlayKey, value: v ? 'Y' : 'N'));

  Future<void> setKeepAwakeIncoming(bool v) =>
      _setBool(kOptionKeepAwakeDuringIncomingSessions, v);

  Future<void> setKeepAwakeOutgoing(bool v) =>
      _write(kOptionKeepAwakeDuringOutgoingSessions, () async {
        await mainSetLocalBoolOption(kOptionKeepAwakeDuringOutgoingSessions, v);
      });

  Future<void> setLang(String code) => _write(kCommConfKeyLang, () async {
        final String value = code.isEmpty ? defaultOptionLang : code;
        await bind.mainSetLocalOption(key: kCommConfKeyLang, value: value);
        final saved = bind.mainGetLocalOption(key: kCommConfKeyLang);
        await bind.mainChangeLanguage(lang: saved);
        MdI18n.reload();
        if (isDesktop) await reloadAllWindows();
      });

  Future<void> setTheme(MdThemeMode m) => _write(kCommConfKeyTheme,
      () => MyTheme.changeDarkMode(ThemeMode.values.byName(m.name)));

  static const qualityRatioKey = 'custom_image_quality';
  static const frameRateKey = 'custom-fps';

  Future<void> setDefaultQuality(String preset, int? ratio) =>
      _serialize(() async {
        final oldPreset = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
        final oldRatio = bind.mainGetUserDefaultOption(key: qualityRatioKey);
        final changePreset = preset != oldPreset;
        final changeRatio = ratio != null && '$ratio' != oldRatio;
        if (changePreset) _requireUnlocked(kOptionImageQuality);
        if (changeRatio) _requireUnlocked(qualityRatioKey);
        if (changeRatio) await _setDisplayDefault(qualityRatioKey, '$ratio');
        try {
          if (changePreset) await _setDisplayDefault(kOptionImageQuality, preset);
        } catch (_) {
          if (changeRatio) await _setDisplayDefault(qualityRatioKey, oldRatio);
          rethrow;
        }
      });

  Future<void> setDefaultFrameRate(int fps) => _serialize(() async {
        _requireUnlocked(frameRateKey);
        await _setDisplayDefault(frameRateKey, '$fps');
      });

  Future<void> _setDisplayDefault(String key, String value) async {
    await bind.mainSetUserDefaultOption(key: key, value: value);
    if (bind.mainGetUserDefaultOption(key: key) != value) {
      throw StateError('Could not save display default: $key');
    }
  }

  Future<void> setApproveMode(MdApproveMode m) =>
      _write(kOptionApproveMode, () async {
        final String value =
            m == MdApproveMode.both ? defaultOptionApproveMode : m.name;
        await gFFI.serverModel.setApproveMode(value);
        await gFFI.serverModel.updatePasswordModel();
      });

  Future<void> setVerifyMethod(MdVerifyMethod m,
      {BuildContext? context}) async {
    _requireUnlocked(kOptionVerificationMethod);
    if (m == MdVerifyMethod.permanent &&
        await bind.mainGetCommon(key: 'permanent-password-set') != 'true') {
      if (context == null || isLocked(permanentPasswordKey)) {
        throw StateError(
            'Set a permanent password before changing the verification method.');
      }
      if (!context.mounted) return;
      await changePermanentPassword(context);
      if (!context.mounted ||
          await bind.mainGetCommon(key: 'permanent-password-set') != 'true') {
        return;
      }
    }
    await _write(kOptionVerificationMethod, () async {
      await gFFI.serverModel.setVerificationMethod(_verificationValues[m]!);
      await gFFI.serverModel.updatePasswordModel();
    });
  }

  Future<void> setTempPasswordLength(int n) async {
    if (!tempPasswordLengths.contains(n)) {
      throw ArgumentError.value(n, 'n', 'Expected 6, 8 or 10');
    }
    final changed = tempPasswordLength != n;
    await _write(temporaryPasswordLengthKey, () async {
      await gFFI.serverModel.setTemporaryPasswordLength(n.toString());
      // A new code of the new length right away, like the old UI did; the
      // 开始协助 page shows it without a manual refresh.
      if (changed) await bind.mainUpdateTemporaryPassword();
      await gFFI.serverModel.updatePasswordModel();
    });
  }

  Future<void> changePermanentPassword(BuildContext context) async {
    if (!context.mounted || !canChangePermanentPassword) return;
    final pin = _customCodePin;
    if (pin.isNotEmpty && !await _checkPin(context, pin)) return;
    if (!context.mounted || !canChangePermanentPassword) return;
    // UU's 设置/修改自定义验证码 form (native sheet on macOS).
    await _runDialog(context, setPasswordDialog, () => mdEditCustomCode(context));
    await load();
  }

  Future<void> setEnableFileTransfer(bool v) =>
      _setBool(kOptionEnableFileTransfer, v);
  Future<void> setEnableClipboard(bool v) =>
      _setBool(kOptionEnableClipboard, v);
  Future<void> setAllowSameAccount(bool v) => _write(
      sameAccountKey,
      () async =>
          await bind.mainSetOption(key: sameAccountKey, value: v ? 'Y' : 'N'));
  Future<void> setAllowRemotePower(bool v) => _write(
      remotePowerKey,
      () async =>
          await bind.mainSetOption(key: remotePowerKey, value: v ? 'Y' : 'N'));
  Future<void> setEnableAudio(bool v) => _setBool(kOptionEnableAudio, v);
  Future<void> setEnableKeyboard(bool v) => _setBool(kOptionEnableKeyboard, v);
  Future<void> setEnableTerminal(bool v) => _setBool(kOptionEnableTerminal, v);
  Future<void> setEnableTunnel(bool v) => _setBool(kOptionEnableTunnel, v);
  Future<void> setEnableCamera(bool v) => _setBool(kOptionEnableCamera, v);
  Future<void> setEnableRemoteRestart(bool v) =>
      _setBool(kOptionEnableRemoteRestart, v);
  Future<void> setEnableRecordSession(bool v) =>
      _setBool(kOptionEnableRecordSession, v);
  Future<void> setEnableBlockInput(bool v) =>
      _setBool(kOptionEnableBlockInput, v);
  Future<void> setEnablePrivacyMode(bool v) =>
      _setBool(kOptionEnablePrivacyMode, v);

  Future<void> setRemoveWallpaper(bool v) => _write(
      kOptionAllowRemoveWallpaper,
      () async => await bind.mainSetOption(
          key: kOptionAllowRemoveWallpaper, value: v ? 'Y' : 'N'));

  Future<void> setIdlePause(int minutes) async {
    await bind.mainSetLocalOption(key: mdIdlePauseKey, value: '$minutes');
    notifyListeners();
  }

  static final _ipv4 = RegExp(
      r"^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]?|0)(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]?|0)){3}(/([1-9]|[1-2][0-9]|3[0-2]))?$");
  static final _ipv6 = RegExp(
      r"^(((?:[0-9A-Fa-f]{1,4}))*((?::[0-9A-Fa-f]{1,4}))*::((?:[0-9A-Fa-f]{1,4}))*((?::[0-9A-Fa-f]{1,4}))*|((?:[0-9A-Fa-f]{1,4}))((?::[0-9A-Fa-f]{1,4})){7})(/([1-9]|[1-9][0-9]|1[0-1][0-9]|12[0-8]))?$");

  /// Asks for the list; an invalid entry shows an error and asks again.
  Future<void> editWhitelist(BuildContext context) async {
    _requireUnlocked(kOptionWhitelist);
    var text = whitelist.join(', ');
    while (true) {
      final input = await showMdTextInput(
        context,
        title: tr('IP 白名单'),
        initial: text,
        hint: tr('例如 192.168.1.0/24, 10.0.0.8'),
        helper: tr('只允许这些 IP 地址或网段连接本机，用逗号分隔；留空表示不限制。'),
      );
      if (input == null || !context.mounted) return;
      final ips = input
          .split(RegExp(r'[\s,;，；]+'))
          .where((e) => e.isNotEmpty)
          .toList();
      final bad = ips.where((ip) => !_ipv4.hasMatch(ip) && !_ipv6.hasMatch(ip));
      if (bad.isNotEmpty) {
        showToast(tr('「{0}」不是有效的 IP 地址或网段', [bad.first]));
        text = input;
        continue;
      }
      await _write(
          kOptionWhitelist,
          () async => await bind.mainSetOption(
              key: kOptionWhitelist,
              value: ips.isEmpty ? defaultOptionWhitelist : ips.join(',')));
      return;
    }
  }

  Future<void> editUnlockPin(BuildContext context) async {
    if (!canUseUnlockPin) return;
    _requireUnlocked(unlockPinKey);
    await _runDialog(
      context,
      () => changeUnlockPinDialog(bind.mainGetUnlockPin(), () {}),
      mdNativeUnlockPin,
    );
    // Whoever just set or changed the PIN keeps this settings session open.
    _unlocked = true;
    await load();
  }

  Future<void> unlockSecurity(BuildContext context) =>
      _unlock(context, network: false);
  Future<void> unlockNetwork(BuildContext context) =>
      _unlock(context, network: true);

  Future<void> _unlock(BuildContext context, {required bool network}) async {
    if (!isDesktop || !bind.mainIsInstalled() || !context.mounted) return;
    if (network ? !_canReadProxy : bind.isOutgoingOnly()) return;
    if (!_pinLocked) return;
    if (mdTouchIdProtect() &&
        await mdTouchIdVerify(tr('解锁客户端锁定')) == 'ok') {
      _unlocked = true;
      notifyListeners();
      return;
    }
    if (!context.mounted) return;
    final accepted = await _checkPin(context, _settingsUnlockPin);
    if (!accepted || !context.mounted) return;
    _unlocked = true;
    notifyListeners();
  }

  Future<bool> _checkPin(BuildContext context, String pin) async {
    var accepted = false;
    final native = await _runDialog(
      context,
      () => checkUnlockPinDialog(pin, () => accepted = true),
      () => mdNativeCheckPin(pin),
    );
    return native ?? accepted;
  }

  /// Call when the settings view closes, to end its authorization.
  void lock() {
    _unlocked = false;
    notifyListeners();
  }

  List<MdKeyboardMode> _availableKeyboardModes() {
    if (bind.isIncomingOnly()) return const [];
    if (isWeb) {
      return bind.mainGetInputSource() == 'Input source 1'
          ? const [MdKeyboardMode.map, MdKeyboardMode.translate]
          : const [MdKeyboardMode.map, MdKeyboardMode.legacy];
    }
    if (!isDesktop) return const [];
    return shouldShowKeyboardModeSetting()
        ? MdKeyboardMode.values
        : const [MdKeyboardMode.map];
  }

  Future<void> setKeyboardMode(MdKeyboardMode m) async {
    if (!_availableKeyboardModes().contains(m)) {
      throw ArgumentError.value(m, 'm', 'Keyboard mode is unavailable');
    }
    await _write(
        kOptionKeyboardMode,
        () => bind.mainSetUserDefaultOption(
            key: kOptionKeyboardMode, value: m.name));
  }

  List<KeyboardShortcutActionEntry> _shortcutActions() => allActionEntries(
        filterKeyboardShortcutActionGroupsForPlatform(
            ShortcutModel.currentPlatformCapabilities()),
      ).toList();

  Map<String, dynamic> _readShortcutConfig() {
    final raw = bind.mainGetLocalOption(key: kShortcutLocalConfigKey);
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) return decoded;
      } on FormatException {
        debugPrint('Invalid keyboard shortcut configuration');
      }
    }
    return {};
  }

  List<Map<String, dynamic>> _defaultBindings() =>
      filterDefaultBindingsForPlatform(
          jsonDecode(bind.mainGetDefaultKeyboardShortcuts()) as List,
          ShortcutModel.currentPlatformCapabilities());

  List<MdShortcut> _readShortcuts(Map<String, dynamic> config) {
    final bindings = shortcutBindingMapsFrom(config['bindings']);
    final defaults = _defaultBindings();
    final isApple = defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    return List.unmodifiable(_shortcutActions().map((action) {
      final current = bindings
          .where((binding) => binding['action'] == action.id)
          .firstOrNull;
      final defaultBinding = defaults
          .where((binding) => binding['action'] == action.id)
          .firstOrNull;
      final combo = ShortcutDisplay.formatFor(action.id, requireEnabled: false);
      final keys = combo?.split('+') ?? const <String>[];
      return MdShortcut(
        id: action.id,
        label: translate(action.labelKey),
        keys: isApple ? keys.map((key) => _keycaps[key] ?? key) : keys,
        isDefault: current?['key'] == defaultBinding?['key'] &&
            setEquals(shortcutModSetFrom(current?['mods']),
                shortcutModSetFrom(defaultBinding?['mods'])),
      );
    }));
  }

  Future<void> _saveShortcuts(
    Map<String, dynamic> config,
    List<Map<String, dynamic>> bindings,
  ) async {
    config['bindings'] = bindings;
    await bind.mainSetLocalOption(
        key: kShortcutLocalConfigKey, value: jsonEncode(config));
    bind.mainReloadKeyboardShortcuts();
  }

  Future<void> editShortcut(BuildContext context, String id) async {
    _requireUnlocked(kShortcutLocalConfigKey);
    final actions = {
      for (final action in _shortcutActions()) action.id: action.labelKey
    };
    final label = actions[id];
    if (label == null) throw ArgumentError.value(id, 'id', 'Unknown shortcut');
    if (!context.mounted || _dialogOpen) return;
    _dialogOpen = true;
    RecordingResult? result;
    try {
      result = await showMdShortcutRecorder(
        context: context,
        actionId: id,
        actionLabel: translate(label),
        existingBindings:
            shortcutBindingMapsFrom(_readShortcutConfig()['bindings']),
        actionLabelLookup: (id) => translate(actions[id] ?? id),
      );
    } finally {
      _dialogOpen = false;
    }
    final recorded = result;
    if (recorded == null || !context.mounted) return;
    await _write(kShortcutLocalConfigKey, () async {
      final config = _readShortcutConfig();
      final bindings = shortcutBindingMapsFrom(config['bindings'])
        ..removeWhere((binding) =>
            binding['action'] == id ||
            binding['action'] == recorded.clearActionId)
        ..add(recorded.binding);
      await _saveShortcuts(config, bindings);
    });
  }

  static const _localShortcutsKey = 'md-local-shortcuts';
  static const _localActionPrefix = 'md_local_only_';

  List<Map<String, dynamic>> _readLocalShortcuts() {
    final raw = bind.mainGetLocalOption(key: _localShortcutsKey);
    if (raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return shortcutBindingMapsFrom(list.map((e) =>
          e is Map ? {...e, 'action': _localActionPrefix} : e));
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveLocalShortcuts(List<Map<String, dynamic>> chords) =>
      bind.mainSetLocalOption(
          key: _localShortcutsKey,
          value: jsonEncode([
            for (final c in chords) {'mods': c['mods'], 'key': c['key']}
          ]));

  List<String> _chordCaps(Map<String, dynamic> chord) {
    final mods = shortcutModSetFrom(chord['mods']);
    const names = {
      'primary': '⌘',
      'ctrl': '⌃',
      'alt': '⌥',
      'shift': '⇧',
    };
    final key = chord['key'] as String;
    const keys = {
      'space': 'Space',
      'enter': '↩',
      'tab': 'Tab',
      'delete': 'Del',
      'backspace': '⌫',
      'arrow_left': '←',
      'arrow_right': '→',
      'arrow_up': '↑',
      'arrow_down': '↓',
    };
    return [
      for (final m in ['ctrl', 'alt', 'shift', 'primary'])
        if (mods.contains(m)) names[m]!,
      keys[key] ??
          (key.startsWith('digit') ? key.substring(5) : key.toUpperCase()),
    ];
  }

  /// Adds a chord ([index] == null) or replaces the one at [index].
  Future<void> editLocalShortcut(BuildContext context, [int? index]) async {
    _requireUnlocked(kShortcutLocalConfigKey);
    if (!context.mounted || _dialogOpen) return;
    final actions = {
      for (final action in _shortcutActions()) action.id: action.labelKey
    };
    final local = _readLocalShortcuts();
    final existing = [
      ...shortcutBindingMapsFrom(_readShortcutConfig()['bindings']),
      for (var i = 0; i < local.length; i++)
        if (i != index) {...local[i], 'action': '$_localActionPrefix$i'},
    ];
    _dialogOpen = true;
    RecordingResult? result;
    try {
      result = await showMdShortcutRecorder(
        context: context,
        actionId: '$_localActionPrefix${index ?? local.length}',
        actionLabel: tr(index == null ? '添加控制端快捷键' : '编辑控制端快捷键'),
        existingBindings: existing,
        actionLabelLookup: (id) => id.startsWith(_localActionPrefix)
            ? tr('仅控制端响应的快捷键')
            : translate(actions[id] ?? id),
      );
    } finally {
      _dialogOpen = false;
    }
    final recorded = result;
    if (recorded == null || !context.mounted) return;
    await _write(kShortcutLocalConfigKey, () async {
      final chords = _readLocalShortcuts();
      final clear = recorded.clearActionId;
      int? cleared;
      if (clear != null && clear.startsWith(_localActionPrefix)) {
        cleared = int.tryParse(clear.substring(_localActionPrefix.length));
      } else if (clear != null) {
        final config = _readShortcutConfig();
        await _saveShortcuts(
            config,
            shortcutBindingMapsFrom(config['bindings'])
              ..removeWhere((b) => b['action'] == clear));
      }
      final chord = {
        'mods': recorded.binding['mods'],
        'key': recorded.binding['key'],
      };
      if (index != null && index < chords.length) {
        chords[index] = chord;
      } else {
        chords.add(chord);
      }
      if (cleared != null && cleared != index && cleared < chords.length) {
        chords.removeAt(cleared);
      }
      await _saveLocalShortcuts(chords);
    });
  }

  Future<void> removeLocalShortcut(int index) =>
      _write(kShortcutLocalConfigKey, () async {
        final chords = _readLocalShortcuts();
        if (index < chords.length) chords.removeAt(index);
        await _saveLocalShortcuts(chords);
      });

  Future<void> resetShortcuts() => _write(kShortcutLocalConfigKey,
      () => _saveShortcuts(_readShortcutConfig(), _defaultBindings()));

  Future<void> setShortcutsEnabled(bool enabled) =>
      _write(kShortcutLocalConfigKey, () => ShortcutModel.setEnabled(enabled));

  String _formatProxy(List<String> socks) {
    if (socks.isEmpty || socks.first.trim().isEmpty) return '';
    final proxy = socks.first.trim();
    final uri = Uri.tryParse(proxy.contains('://') ? proxy : 'socks5://$proxy');
    if (uri == null || uri.host.isEmpty) return '';
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return '${uri.scheme.toUpperCase()} $host${uri.hasPort ? ':${uri.port}' : ''}';
  }

  Future<void> editProxy(BuildContext context) async {
    if (isMacOS) return editMacProxy(context);
    _requireUnlocked(proxyKey);
    await _runDialog(context, changeSocks5Proxy);
    await load();
  }

  Future<void> editWindowsProxy(bool Function() active) async {
    if (!active() || isLocked(proxyKey)) return;
    final socks = await bind.mainGetSocks();
    return showMdWindowsProxy(
      socks.length == 3 ? socks : const ['', '', ''],
      active: active,
      maxPasswordLength: bind.mainMaxEncryptLen(),
      save: (proxy, username, password, mayCommit) async {
        if (proxy.isNotEmpty) {
          final host = proxy.contains('://') ? proxy.split('://')[1] : proxy;
          final error = await bind.mainTestIfValidServer(
              server: host, testWithProxy: false);
          if (error.isNotEmpty) return translate(error);
        }
        await _write(proxyKey, () async {
          if (!mayCommit()) return;
          await bind.mainSetSocks(
              proxy: proxy, username: username, password: password);
        });
        return '';
      },
    );
  }

  Future<void> editMacProxy(BuildContext context,
      {bool Function()? settingsActive}) async {
    if (!context.mounted || _dialogOpen || settingsActive?.call() == false) {
      return;
    }
    _requireUnlocked(proxyKey);
    final socks = await bind.mainGetSocks();
    if (settingsActive?.call() == false || isLocked(proxyKey)) return;
    await _runMacProxyDialog(
        context, socks.length == 3 ? socks : const ['', '', ''],
        parentSettings: settingsActive != null,
        save: (proxy, username, password) async {
      if (proxy.isNotEmpty) {
        final host = proxy.contains('://') ? proxy.split('://')[1] : proxy;
        final error = await bind.mainTestIfValidServer(
            server: host, testWithProxy: false);
        if (error.isNotEmpty) return translate(error);
      }
      await _write(proxyKey, () async {
        if (!context.mounted || settingsActive?.call() == false) {
          throw StateError('Proxy settings closed');
        }
        await bind.mainSetSocks(
            proxy: proxy, username: username, password: password);
      });
      return '';
    });
  }

  Future<void> _runMacProxyDialog(BuildContext context, List<String> socks,
      {required bool parentSettings, required MdProxySave save}) async {
    if (!context.mounted || _dialogOpen) return;
    _dialogOpen = true;
    try {
      await showMdMacProxy(context, socks,
          parentSettings: parentSettings,
          maxPasswordLength: bind.mainMaxEncryptLen(),
          save: save);
    } finally {
      _dialogOpen = false;
    }
  }

  Future<void> clearProxy() => _write(
      proxyKey, () => bind.mainSetSocks(proxy: '', username: '', password: ''));

  Future<void> setDirectAccess(bool v) => _setBool(kOptionDirectServer, v);
  Future<void> setVirtualDisplay(bool v) => _write(
      virtualDisplayKey,
      () async => await bind.mainSetLocalOption(
          key: virtualDisplayKey, value: v ? 'Y' : 'N'));

  Future<void> setIpDirect(bool v) async {
    await _write(
        ipDirectKey,
        () async =>
            await bind.mainSetOption(key: ipDirectKey, value: v ? 'Y' : 'N'));
    // The service starts the listener on its own schedule; look again.
    if (v && (_ipDirectInfo?.port ?? 0) == 0) {
      Future.delayed(const Duration(seconds: 2), load);
    }
  }

  static Future<({String fingerprint, int port})?> _readIpDirectInfo() async {
    try {
      final info = jsonDecode(await bind.cmGetConfig(name: _ipDirectInfoKey));
      if (info is! Map) return null;
      final fingerprint = '${info['fingerprint'] ?? ''}';
      if (fingerprint.isEmpty) return null;
      return (
        fingerprint: fingerprint,
        port: (info['port'] as num?)?.toInt() ?? 0
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> setDirectPort(String port) async {
    final number = int.tryParse(port);
    if (port.isNotEmpty &&
        (RegExp(r'[^0-9]').hasMatch(port) ||
            number == null ||
            number < 1 ||
            number > 65535)) {
      throw ArgumentError.value(
          port, 'port', 'Expected 1–65535 or an empty string');
    }
    await _write(
        kOptionDirectAccessPort,
        () => bind.mainSetOption(
            key: kOptionDirectAccessPort, value: number?.toString() ?? ''));
  }

  static final _dialogTag =
      RegExp(r'^BackButtonInterceptor: (\d+),', multiLine: true);

  Set<String> _openDialogTags() => _dialogTag
      .allMatches(BackButtonInterceptor.describe())
      .map((match) => match[1]!)
      .where(gFFI.dialogManager.existing)
      .toSet();

  Future<bool?> _runDialog(
    BuildContext context,
    void Function() open, [
    Future<bool?> Function()? openNative,
  ]) async {
    if (!context.mounted || _dialogOpen) return false;
    _dialogOpen = true;
    try {
      final result = await openNative?.call();
      if (result != null || !context.mounted) return result;
      await MdShellRouteObserver.instance.withFormOverlay(() async {
        // The dialog manager registers a back interceptor with the overlay tag.
        final before = _openDialogTags();
        await Function.apply(open, const []);
        final tag = _openDialogTags().difference(before).firstOrNull;
        if (tag == null) return;
        while (context.mounted && gFFI.dialogManager.existing(tag)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (!context.mounted && gFFI.dialogManager.existing(tag)) {
          gFFI.dialogManager.dismissByTag(tag);
        }
      });
      return null;
    } finally {
      _dialogOpen = false;
    }
  }
}

/// UU Remote: opening the app is enough to be controllable; it has no switch
/// that stops the background service. A service stopped by the old
/// 开机自动启动 / 允许他人远程协助 switches starts again when the app opens
/// (the system asks for an administrator once: macOS password, Windows UAC).
/// Called where runMainApp shows the window at launch (custom/apply.py), so
/// not by the hidden start at login (开机自动启动), which must not raise an
/// administrator prompt; the next launch that shows the window resumes it.
Future<void> mdResumeServiceOnLaunch() async {
  if (!isDesktop || bind.isOutgoingOnly()) return;
  if (!bind.mainIsInstalled() || !await mainGetBoolOption(kOptionStopService)) {
    return;
  }
  final s = MdSettings.instance;
  try {
    await s.load();
    await s.resumeStoppedService();
  } catch (e) {
    debugPrint('MyDesk: could not restart the background service: $e');
  }
}
