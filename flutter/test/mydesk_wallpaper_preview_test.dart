import 'dart:async';
import 'dart:io';

import 'package:flutter_hbb/mydesk/native/md_native.dart';
import 'package:flutter_hbb/mydesk/native/md_shell.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('wallpaper preview retries after the native shell rejects an image',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final previous = MdShell.available;
    MdShell.available = true;
    addTearDown(() {
      MdShell.available = previous;
      messenger.setMockMethodCallHandler(mdNativeChannel, null);
    });

    final bytes = await File('assets/icon.png').readAsBytes();
    final rejected = Completer<void>();
    final retried = Completer<void>();
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      expect(call.method, 'shellImage');
      expect(call.arguments['key'], 'wallpaper-preview');
      if (!rejected.isCompleted) {
        rejected.complete();
        return false;
      }
      retried.complete();
      return true;
    });

    MdShell.wallpaperPreview('wp-test', 'wallpaper', bytes);
    await rejected.future;
    await Future<void>.delayed(Duration.zero);
    MdShell.wallpaperPreview('wp-test', 'wallpaper', bytes);
    await retried.future.timeout(const Duration(seconds: 5));
  }, skip: !Platform.isMacOS && !Platform.isWindows);
}
