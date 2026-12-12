import 'package:flutter_hbb/common.dart' show gFFI, initGlobalFFI, isTest;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/settings/settings_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  final options = <String, String>{};
  final local = <String, String>{};
  final userDefaults = <String, String>{};
  final fixed = <String>{};
  bool installed = false;
  String unlockPin = '1234';
  bool permanentPasswordSet = true;
  bool permanentPasswordChangesDisabled = false;
  String sources = '[["Input source 1","tip"],["Input source 2","tip"]]';
  List<String> socks = ['http://user:secret@[::1]:8080', 'user', 'secret'];

  @override
  bool isCustomClient({dynamic hint}) => false;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;

  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  bool isDisableSettings({dynamic hint}) => false;

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  bool mainIsInstalled({dynamic hint}) => installed;

  @override
  bool mainIsInstalledDaemon({required bool prompt, dynamic hint}) => installed;

  @override
  bool mainCurrentIsWayland({dynamic hint}) => false;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) =>
      fixed.contains(key);

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) =>
      permanentPasswordChangesDisabled &&
              key == kOptionDisableChangePermanentPassword
          ? 'Y'
          : '';

  @override
  String mainGetUnlockPin({dynamic hint}) => unlockPin;

  @override
  Future<String> mainGetLangs({dynamic hint}) async => '[["en","English"]]';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetOptionSync({required String key, dynamic hint}) =>
      options[key] ?? '';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async =>
      mainGetOptionSync(key: key);

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    options[key] = value;
  }

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) =>
      userDefaults[key] ?? '';

  @override
  Future<void> mainSetUserDefaultOption(
      {required String key, required String value, dynamic hint}) async {
    userDefaults[key] = value;
  }

  @override
  String mainSupportedInputSource({dynamic hint}) => sources;

  @override
  String mainGetDefaultKeyboardShortcuts({dynamic hint}) =>
      '[{"action":"toggle_fullscreen","key":"enter","mods":["primary","alt"]}]';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    local[key] = value;
  }

  @override
  void mainReloadKeyboardShortcuts({dynamic hint}) {}

  @override
  Future<List<String>> mainGetSocks({dynamic hint}) async => socks;

  @override
  Future<void> mainSetSocks({
    required String proxy,
    required String username,
    required String password,
    dynamic hint,
  }) async {
    socks = [proxy, username, password];
  }

  @override
  Future<String> mainGetCommon({required String key, dynamic hint}) async =>
      key == 'permanent-password-set' ? permanentPasswordSet.toString() : '';

  @override
  Future<String> mainGetTemporaryPassword({dynamic hint}) async => '123456';

  @override
  Future<void> mainUpdateTemporaryPassword({dynamic hint}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settings = MdSettings.instance;
  late _Binding binding;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_Binding());
    await initGlobalFFI();
  });
  tearDownAll(() => isTest = false);

  setUp(() async {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    await settings.load();
  });

  test('preview checks default off and persist across settings reloads', () async {
    expect(settings.checkPreview, isFalse);
    for (final enabled in [true, false]) {
      await settings.setCheckPreview(enabled);
      await settings.load();
      expect(settings.checkPreview, enabled);
    }
  });

  test('enum choices read and write the upstream option values', () async {
    expect(settings.approveMode, MdApproveMode.both);
    for (final entry in const {
      MdApproveMode.password: 'password',
      MdApproveMode.click: 'click',
      MdApproveMode.both: '',
    }.entries) {
      await settings.setApproveMode(entry.key);
      expect(binding.options[kOptionApproveMode], entry.value);
      expect(settings.approveMode, entry.key);
    }

    expect(settings.verifyMethod, MdVerifyMethod.both);
    await settings.setApproveMode(MdApproveMode.password);
    for (final entry in const {
      MdVerifyMethod.temporary: 'use-temporary-password',
      MdVerifyMethod.permanent: 'use-permanent-password',
      MdVerifyMethod.both: 'use-both-passwords',
    }.entries) {
      await settings.setVerifyMethod(entry.key);
      expect(binding.options[kOptionVerificationMethod], entry.value);
      expect(settings.verifyMethod, entry.key);
      expect(gFFI.serverModel.verificationMethod, entry.value);
      expect(gFFI.serverModel.serverPasswd.text,
          entry.key == MdVerifyMethod.permanent ? '-' : '123456');
    }

    for (final mode in MdKeyboardMode.values) {
      await settings.setKeyboardMode(mode);
      expect(binding.userDefaults[kOptionKeyboardMode], mode.name);
      expect(settings.keyboardMode, mode);
    }
    binding.sources = '[["Input source 2","tip"]]';
    await settings.load();
    expect(settings.keyboardModes, [MdKeyboardMode.map]);
    expect(settings.keyboardMode, MdKeyboardMode.map);
    await expectLater(settings.setKeyboardMode(MdKeyboardMode.translate),
        throwsArgumentError);

    await settings.setShortcutsEnabled(true);
    final fullscreen =
        settings.shortcuts.singleWhere((s) => s.id == 'toggle_fullscreen');
    expect(settings.shortcutsEnabled, isTrue);
    expect(fullscreen.keys, hasLength(3));
    expect(fullscreen.isDefault, isTrue);

    for (final mode in MdThemeMode.values) {
      binding.local[kCommConfKeyTheme] =
          mode == MdThemeMode.system ? '' : mode.name;
      await settings.load();
      expect(settings.theme, mode);
    }
  });

  test(
      'loads the saved method and notifies after changes from the legacy model',
      () async {
    final server = gFFI.serverModel;
    binding.options[kOptionVerificationMethod] = 'use-permanent-password';
    await settings.load();
    expect(settings.verifyMethod, MdVerifyMethod.permanent);

    final seen = <MdVerifyMethod>[];
    void onChange() => seen.add(settings.verifyMethod);
    settings.addListener(onChange);
    addTearDown(() => settings.removeListener(onChange));

    await server.setVerificationMethod('use-temporary-password');
    await server.updatePasswordModel();
    expect(seen, [MdVerifyMethod.temporary]);
    expect(server.serverPasswd.text, '123456');
  });

  test('permanent-only refuses a missing password even if edits are disabled',
      () async {
    binding.permanentPasswordSet = false;
    binding.permanentPasswordChangesDisabled = true;
    await settings.setVerifyMethod(MdVerifyMethod.temporary);

    await expectLater(
        settings.setVerifyMethod(MdVerifyMethod.permanent), throwsStateError);
    expect(
        binding.options[kOptionVerificationMethod], 'use-temporary-password');
    expect(settings.verifyMethod, MdVerifyMethod.temporary);
    expect(gFFI.serverModel.serverPasswd.text, '123456');
  });

  test('valid ports persist and notify, invalid ports leave the option intact',
      () async {
    final seen = <String>[];
    void onChange() => seen.add(settings.directPort);
    settings.addListener(onChange);
    addTearDown(() => settings.removeListener(onChange));

    for (final port in ['1', '65535', '']) {
      await settings.setDirectPort(port);
      expect(binding.options[kOptionDirectAccessPort], port);
      expect(settings.directPort, port);
    }
    for (final port in [
      '0',
      '65536',
      '-1',
      '+1',
      '0x50',
      '1.5',
      ' 80',
      '80\n',
      'a'
    ]) {
      await expectLater(settings.setDirectPort(port), throwsArgumentError);
      expect(binding.options[kOptionDirectAccessPort], '');
    }
    expect(seen, ['1', '65535', '']);
  });

  test('custom code requires a configured PIN while other settings stay locked',
      () async {
    binding.installed = true;
    binding.unlockPin = '';
    await settings.load();

    expect(settings.isLocked(MdSettings.permanentPasswordKey), isFalse);
    expect(settings.isLocked(kOptionVerificationMethod), isTrue);
    expect(settings.isLocked(MdSettings.proxyKey), isTrue);

    binding.unlockPin = '1234';
    expect(settings.isLocked(MdSettings.permanentPasswordKey), isTrue);

    binding.unlockPin = '';
    binding.permanentPasswordChangesDisabled = true;
    expect(settings.isLocked(MdSettings.permanentPasswordKey), isTrue);
  });

  test(
      'admin and installed-client locks prevent writes and proxy summaries hide credentials',
      () async {
    expect(settings.proxySummary, 'HTTP [::1]:8080');
    await settings.clearProxy();
    expect(settings.proxySummary, isEmpty);

    await settings.setAllowAssist(false);
    expect(binding.options[kOptionStopService], 'Y');
    expect(settings.serviceRunning, isFalse);
    await settings.setServiceRunning(true);
    expect(settings.allowAssist, isTrue);

    binding.fixed.add(kOptionDirectAccessPort);
    await expectLater(settings.setDirectPort('80'), throwsStateError);
    expect(binding.options[kOptionDirectAccessPort], isNull);

    binding.installed = true;
    await settings.load();
    expect(settings.hasUnlockPin, isTrue);
    expect(settings.isLocked(kOptionApproveMode), isTrue);
    expect(settings.isLocked(MdSettings.proxyKey), isTrue);
    await expectLater(settings.setAllowAssist(false), throwsStateError);
    expect(settings.allowAssist, isTrue);
  });
}
