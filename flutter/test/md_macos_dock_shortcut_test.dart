import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart' as app show isMacOS;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/mydesk/native/md_remote_chrome.dart';
import 'package:flutter_hbb/mydesk/native/md_remote_panels.dart';
import 'package:flutter_hbb/mydesk/remote/auto_unlock.dart' show MdAutoUnlock;
import 'package:flutter_hbb/mydesk/remote/floating_ball.dart';
import 'package:flutter_hbb/mydesk/remote/session_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

const _hideOption = 'mydesk-hide-floating-ball';

class _DockBinding extends Fake implements RustdeskImpl {
  final writes = <String>[];

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == _hideOption ? 'Y' : '';

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    if (key == _hideOption) writes.add(value);
  }

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';

  @override
  String? sessionGetCommonSync(
          {required UuidValue sessionId,
          required String key,
          required String param,
          dynamic hint}) =>
      null;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetInputSource({dynamic hint}) => 'Input source 2';

  @override
  int versionToNumber({required String v, dynamic hint}) =>
      v.split('.').fold(0, (result, part) => result * 1000 + int.parse(part));

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

class _DockSession extends Fake implements FFI {
  @override
  final id = '123456789';
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final connType = ConnType.defaultConn;
  @override
  final closed = false;
  @override
  MdAutoUnlock? get autoUnlock => null;
  @override
  late final ffiModel = FfiModel(WeakReference<FFI>(this));
  @override
  late final inputModel = InputModel(WeakReference<FFI>(this));
  @override
  late final qualityMonitorModel =
      QualityMonitorModel(WeakReference<FFI>(this));
  @override
  late final shortcutModel = ShortcutModel(WeakReference<FFI>(this));
}

void main() {
  testWidgets(
      'Flutter input in view-only can restore the native fullscreen dock',
      (tester) async {
    const channel = MethodChannel('mydesk/remote_chrome');
    final messenger = tester.binding.defaultBinaryMessenger;
    final binding = _DockBinding();
    platformFFI.setBindingForTesting(binding);
    stateGlobal.getInputSource(force: true);
    MdRemotePanels.enabled = true;
    stateGlobal.fullscreen.value = false;
    final showTabBar = stateGlobal.showTabBar.value;
    stateGlobal.showTabBar.value = false;

    final ffi = _DockSession();
    initSharedStates(ffi.id);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      stateGlobal.fullscreen.value = false;
      stateGlobal.showTabBar.value = showTabBar;
      MdRemotePanels.enabled = false;
      removeSharedStates(ffi.id);
    });
    ffi.ffiModel.pi
      ..hostname = 'Test computer'
      ..version = '1.5.5';
    ffi.ffiModel.setViewOnly(ffi.id, true);
    ffi.ffiModel.waitForFirstImage.value = false;
    final controller =
        DesktopTabController(tabType: DesktopTabType.remoteScreen);
    final session = MyDeskSessionState()..onFirstImage(ffi, controller);
    controller.state.value.tabs.add(TabInfo(
      label: ffi.ffiModel.pi.hostname,
      key: ffi.id,
      page: RemotePage(
          id: ffi.id, sessionId: ffi.sessionId, toolbarState: session),
    ));

    final snapshots = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'snapshot') {
        snapshots.add(call.arguments as Map<Object?, Object?>);
      }
      return null;
    });
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MdRemoteChromeHost(
        controller: controller,
        windowId: 1,
        child: Focus(
          autofocus: true,
          onKeyEvent: (_, event) => ffi.inputModel.handleKeyEvent(event),
          child: const SizedBox.expand(),
        ),
      ),
    ));
    expect(snapshots.last['hideFloatingBall'], isTrue);
    stateGlobal.fullscreen.value = true;
    await tester.pumpAndSettle();
    final hidden = snapshots.last;
    expect(hidden['ready'], isTrue);
    expect((hidden['fullscreenDock'] as Map)['viewOnly'], isTrue);
    expect(hidden['hideFloatingBall'], isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft,
        platform: 'macos');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft,
        platform: 'macos');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyO, platform: 'macos');
    expect(binding.writes, ['']);
    ffi.shortcutModel.onTriggered('md_toggle_floating_ball');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft, platform: 'macos');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft,
        platform: 'macos');
    await tester.pumpAndSettle();

    expect(binding.writes, ['']);
    expect(snapshots.last['selected'], ffi.sessionId.toString());
    expect(snapshots.last['fullscreenDock'], isA<Map>());
    expect(snapshots.last['hideFloatingBall'], isFalse);
    expect(find.byType(MdFloatingBallShortcut), findsOneWidget);
    expect(find.byType(MdFloatingBall), findsNothing);
  }, skip: !app.isMacOS);
}
