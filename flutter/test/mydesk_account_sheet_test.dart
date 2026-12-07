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
