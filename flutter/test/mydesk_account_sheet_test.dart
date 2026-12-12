import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_hbb/mydesk/native/md_native.dart';
import 'package:flutter_hbb/mydesk/native/md_sheet.dart';
import 'package:flutter_hbb/mydesk/native/md_shell.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    final previous = MdShell.available;
    MdShell.available = null;
    addTearDown(() {
      MdShell.available = previous;
      messenger.setMockMethodCallHandler(mdNativeChannel, null);
    });
  });

  test('busy account form waits for the current sheet before falling back',
      () async {
    final opened = Completer<void>();
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      if (call.method == 'sheetShow') opened.complete();
      return true;
    });
    final first = MdSheet.show(build: () => {}, onEvent: (_, __, ___) {});
    await opened.future;
    expect(
      await MdSheet.show(
        replaceExisting: false,
        build: () => {},
        onEvent: (_, __, ___) {},
      ),
      isFalse,
    );

    var reachedFallback = false;
    final idle = MdSheet.waitUntilIdle().then((_) => reachedFallback = true);
    await Future<void>.value();
    expect(reachedFallback, isFalse);
    expect(await MdSheet.closeOpen(), isTrue);
    expect(await first, isTrue);
    expect(await idle, isTrue);
  }, skip: !Platform.isMacOS);

  test('a Settings vault form leaves the main sheet open and interactive',
      () async {
    final mainShown = Completer<String>();
    final settingsShown = Completer<String>();
    final closed = <Object?>[];
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'sheetShow') {
        final shown = args['parent'] == 'settings' ? settingsShown : mainShown;
        shown.complete(args['sheet'] as String);
      } else if (call.method == 'sheetClose') {
        closed.add(args['sheet']);
      }
      return true;
    });

    Future<void> dismiss(String token) => messenger.handlePlatformMessage(
          mdNativeChannel.name,
          const StandardMethodCodec().encodeMethodCall(MethodCall('sheetEvent', {
            'sheet': token,
            'id': 'cancel',
          })),
          (_) {},
        );

    final main = MdSheet.show(
      build: () => {},
      onEvent: (sheet, _, __) => sheet.close(),
    );
    final mainToken = await mainShown.future;
    final settings = MdSheet.show(
      settingsWindow: true,
      build: () => {'vaultUnlock': true},
      onEvent: (sheet, _, __) => sheet.close(),
    );
    final settingsToken = await settingsShown.future;

    await dismiss(settingsToken);
    expect(await settings, isTrue);
    expect(closed, [settingsToken]);
    await dismiss(mainToken);
    expect(await main, isTrue);
    expect(closed, [settingsToken, mainToken]);
  }, skip: !Platform.isMacOS);

  test('a deferred native presentation error returns false to the caller',
      () async {
    final token = Completer<Object?>();
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      if (call.method == 'sheetShow') {
        token.complete((call.arguments as Map)['sheet']);
      }
      return true;
    });
    final showing = MdSheet.show(
      replaceExisting: false,
      build: () => {},
      onEvent: (_, __, ___) {},
    );
    await messenger.handlePlatformMessage(
      mdNativeChannel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall('sheetEvent', {
        'sheet': await token.future,
        'id': '_failed',
      })),
      (_) {},
    );
    expect(await showing, isFalse);
  }, skip: !Platform.isMacOS);

  test('a sheet that requests fallback reports a shell layout failure',
      () async {
    final token = Completer<Object?>();
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      if (call.method == 'sheetShow') {
        token.complete((call.arguments as Map)['sheet']);
      }
      return true;
    });
    final showing = MdSheet.show(
      fallbackOnShellFailure: true,
      build: () => {},
      onEvent: (_, __, ___) {},
    );
    await messenger.handlePlatformMessage(
      mdNativeChannel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall('sheetEvent', {
        'sheet': await token.future,
        'id': '_closed',
        'value': 'shellLayoutFailed',
      })),
      (_) {},
    );
    expect(await showing, isFalse);
  }, skip: !Platform.isMacOS);
}
