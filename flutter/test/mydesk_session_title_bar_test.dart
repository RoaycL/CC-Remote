import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show MyTheme, isTest;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/remote/session_state.dart';
import 'package:flutter_hbb/mydesk/remote/session_title_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _TitleBarBinding extends Fake implements RustdeskImpl {
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      'Test computer';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

void main() {
  testWidgets('the selected monitor does not move or maximize the window',
      (tester) async {
    isTest = true;
    addTearDown(() => isTest = false);
    platformFFI.setBindingForTesting(_TitleBarBinding());
    const id = '123456789';
    final ffi = FFI(const Uuid().v4obj())..id = id;
    final display = Display()
      ..width = 1920
      ..height = 1080;
    ffi.ffiModel.pi.displays.add(display);
    ConnectionTypeState.init(id);
    final controller =
        DesktopTabController(tabType: DesktopTabType.remoteScreen);
    final session = MyDeskSessionState()..onFirstImage(ffi, controller);
    controller.state.value.tabs.add(TabInfo(
      key: id,
      label: id,
      page: RemotePage(id: id, toolbarState: session),
    ));
    addTearDown(() {
      removeSharedStates(id);
      ConnectionTypeState.delete(id);
    });

    var windowTaps = 0;
    var windowDrags = 0;
    await tester.pumpWidget(MaterialApp(
      theme: MyTheme.lightTheme,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            height: 28,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => windowTaps++,
              onPanStart: (_) => windowDrags++,
              child: MyDeskSessionTitleBar(
                controller: controller,
                peerTabs: const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    ));

    final monitor = find.text('显示屏1 (1920×1080)');
    await tester.tap(monitor);
    await tester.tap(monitor);
    await tester.drag(monitor, const Offset(0, 50));
    expect(windowTaps, 0);
    expect(windowDrags, 0);

    const emptyBar = Offset(750, 14);
    await tester.tapAt(emptyBar);
    await tester.dragFrom(emptyBar, const Offset(0, 50));
    expect(windowTaps, 1);
    expect(windowDrags, 1);
    await tester.pumpWidget(const SizedBox());
  });
}
