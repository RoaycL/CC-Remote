import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart'
    show OverlayKeyState, gFFI, globalKey, initGlobalFFI, isTest;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/i18n/i18n.dart' show tr;
import 'package:flutter_hbb/mydesk/security/app_lock.dart';
import 'package:flutter_hbb/mydesk/security/lock_native.dart';
import 'package:flutter_test/flutter_test.dart';

class _LockBinding extends Fake implements RustdeskImpl {
  final local = <String, String>{};
  final options = <String, String>{};
  String unlockPin = '';
  String wrongPinMessage = 'Wrong PIN';
  bool unlockPinDisabled = false;
  bool superUserResult = true;
  int superUserChecks = 0;

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableAccount({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name == 'Wrong PIN' ? wrongPinMessage : name;

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) =>
      key == kOptionDisableUnlockPin && unlockPinDisabled ? 'Y' : '';

  @override
  String mainGetUnlockPin({dynamic hint}) => unlockPin;

  @override
  Future<bool> mainCheckSuperUserPermission({dynamic hint}) async {
    superUserChecks++;
    return superUserResult;
  }

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    local[key] = value;
  }

  @override
  Future<void> mainSetOption(
      {required String key, required String value, dynamic hint}) async {
    options[key] = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final appLock = MdAppLock.instance;
  late _LockBinding binding;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_LockBinding());
    await initGlobalFFI();
  });

  tearDownAll(() {
    appLock.isDesktopOverride = null;
    appLock.isWebOverride = null;
    appLock.canUseSystemAuthOverride = null;
    isTest = false;
  });

  setUp(() {
    binding = _LockBinding();
    platformFFI.setBindingForTesting(binding);
    appLock.isDesktopOverride = true;
    appLock.isWebOverride = false;
    appLock.canUseSystemAuthOverride = true;
    appLock.reload();
  });

  test('availability reflects PIN and system auth support', () {
    expect(appLock.available, isTrue);

    appLock.canUseSystemAuthOverride = false;
    expect(appLock.available, isFalse);

    binding.unlockPin = '2468';
    expect(appLock.available, isTrue);

    binding.unlockPinDisabled = true;
    expect(appLock.available, isFalse);

    binding.unlockPinDisabled = false;
    appLock.isDesktopOverride = false;
    expect(appLock.available, isFalse);

    appLock.isDesktopOverride = true;
    appLock.isWebOverride = true;
    expect(appLock.available, isFalse);
  });

  test('lock persists across reloads without touching service options',
      () async {
    var notifications = 0;
    void onChange() => notifications++;
    appLock.addListener(onChange);
    addTearDown(() => appLock.removeListener(onChange));

    expect(appLock.locked, isFalse);
    appLock.lock();
    await Future<void>.delayed(Duration.zero);

    expect(appLock.locked, isTrue);
    expect(binding.local[MdAppLock.lockedKey], 'Y');
    expect(binding.options.containsKey(kOptionStopService), isFalse);
    expect(notifications, 1);

    // Relaunch simulation: reload reads persisted locked flag.
    appLock.reload();
    expect(appLock.locked, isTrue);

    // When unavailable, lock() is a no-op and locked reports false.
    binding.local.clear();
    appLock.canUseSystemAuthOverride = false;
    appLock.reload();
    appLock.lock();
    expect(appLock.locked, isFalse);
    expect(binding.local[MdAppLock.lockedKey], isNull);
  });

  testWidgets('unlock falls back to system auth when no PIN is set',
      (tester) async {
    const channel = MethodChannel('window_manager');
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isMinimized') return false;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));

    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        ctx = context;
        return const SizedBox.shrink();
      }),
    ));

    appLock.lock();
    await tester.pump();
    expect(appLock.locked, isTrue);

    binding.superUserResult = false;
    expect(await appLock.unlock(ctx), isFalse);
    expect(binding.superUserChecks, 1);
    expect(appLock.locked, isTrue);
    expect(binding.local[MdAppLock.lockedKey], 'Y');

    binding.superUserResult = true;
    expect(await appLock.unlock(ctx), isTrue);
    expect(binding.superUserChecks, 2);
    expect(appLock.locked, isFalse);
    expect(binding.local[MdAppLock.lockedKey], '');
  });

  test('the initial SwiftUI lock cover advertises a configured PIN', () {
    final cover = MdLockNative.instance;
    expect(cover.state(inlinePin: true), isNot(contains('pinLabel')));

    binding.unlockPin = '2468';
    appLock.lock();
    expect(cover.state(inlinePin: true)['pinLabel'], tr('输入解锁 PIN'));

    binding.unlockPinDisabled = true;
    expect(cover.state(inlinePin: true), isNot(contains('pinLabel')));
  });

  testWidgets('the native cover stays locked after a wrong PIN',
      (tester) async {
    binding.unlockPin = '2468';
    binding.wrongPinMessage = 'PIN incorrect';
    final cover = MdLockNative.instance;
    late BuildContext context;
    await tester.pumpWidget(Builder(builder: (ctx) {
      context = ctx;
      return const SizedBox.shrink();
    }));

    appLock.lock();
    await cover.onEvent(context, 'unlock', enteredPin: '0000');
    expect(appLock.locked, isTrue);
    expect(binding.local[MdAppLock.lockedKey], 'Y');
    expect(cover.state(inlinePin: true)['error'], 'PIN incorrect');

    await cover.onEvent(context, 'unlock', enteredPin: '2468');
    expect(appLock.locked, isFalse);
    expect(binding.local[MdAppLock.lockedKey], '');
    expect(cover.state(), isNot(contains('error')));
    expect(binding.superUserChecks, 0);
  });

  testWidgets('unlock verifies upstream unlock PIN dialog when PIN is set',
      (tester) async {
    binding.unlockPin = '1357';
    final overlayKey = OverlayKeyState();
    gFFI.dialogManager.setOverlayState(overlayKey);

    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      home: Overlay(
        key: overlayKey.key,
        initialEntries: [
          OverlayEntry(
            builder: (context) {
              ctx = context;
              return const Scaffold(body: SizedBox.shrink());
            },
          ),
        ],
      ),
    ));

    appLock.lock();
    await tester.pump();
    expect(appLock.locked, isTrue);

    final unlockFuture = appLock.unlock(ctx);
    await tester.pump();

    // Enter wrong PIN first, then correct PIN.
    await tester.enterText(find.byType(TextField), '0000');
    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(find.text('Wrong PIN'), findsOneWidget);
    expect(appLock.locked, isTrue);

    await tester.enterText(find.byType(TextField), '1357');
    await tester.tap(find.text('OK'));
    await tester.pump(const Duration(milliseconds: 150));

    expect(await unlockFuture, isTrue);
    expect(binding.superUserChecks, 0);
    expect(appLock.locked, isFalse);
    expect(binding.local[MdAppLock.lockedKey], '');
  });
}
