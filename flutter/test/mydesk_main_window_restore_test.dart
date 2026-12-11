import 'package:flutter/services.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/home.dart';
import 'package:flutter_test/flutter_test.dart';

class _SavedMaximizedWindow extends Fake implements RustdeskImpl {
  @override
  String mainGetEnv({required String key, dynamic hint}) => '';

  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      k == 'wm_Main'
          ? '{"width":1370.0,"height":940.0,"offsetWidth":834.0,'
              '"offsetHeight":383.0,"isMaximized":true}'
          : '';
}

void main() {
  testWidgets('saved maximized window first shows at maximized bounds',
      (tester) async {
    platformFFI.setBindingForTesting(_SavedMaximizedWindow());

    const window = MethodChannel('window_manager');
    const screen = MethodChannel('flutter/windowsize');
    final messenger = tester.binding.defaultBinaryMessenger;
    const maximized = Rect.fromLTWH(-9, -9, 2578, 1458);
    var bounds = const Rect.fromLTWH(12, 12, 1000, 750);
    var visible = false;
    final shownBounds = <Rect>[];
    messenger.setMockMethodCallHandler(screen, (_) async => []);
    messenger.setMockMethodCallHandler(window, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'setBounds':
          bounds = Rect.fromLTWH(
              args?['x'] ?? bounds.left,
              args?['y'] ?? bounds.top,
              args?['width'] ?? bounds.width,
              args?['height'] ?? bounds.height);
          if (visible) shownBounds.add(bounds);
          break;
        case 'getBounds':
          return {
            'x': bounds.left,
            'y': bounds.top,
            'width': bounds.width,
            'height': bounds.height,
          };
        case 'maximize':
          visible = true;
          bounds = maximized;
          shownBounds.add(bounds);
          break;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(window, null);
      messenger.setMockMethodCallHandler(screen, null);
    });

    await restoreMyDeskMainWindow();

    expect(shownBounds, [maximized]);
  });
}
