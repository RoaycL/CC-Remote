import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart' show OverlayDialogManager;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart' show FFI;
import 'package:flutter_hbb/models/platform_model.dart' show platformFFI;
import 'package:flutter_hbb/mydesk/native/md_macos_session_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;
}

class _Ffi extends Fake implements FFI {
  @override
  final sessionId = const Uuid().v4obj();

  @override
  final dialogManager = OverlayDialogManager();

  @override
  bool get closed => false;
}

void main() {
  late DesktopTabController controller;

  setUp(() {
    platformFFI.setBindingForTesting(_Binding());
    controller = Get.put(DesktopTabController(
      tabType: DesktopTabType.remoteScreen,
      onRemoved: (_, __) {},
    ));
  });
  tearDown(Get.reset);

  TabInfo addTab(String id, _Ffi ffi) {
    Get.put<FFI>(ffi, tag: id);
    final tab = TabInfo(key: id, label: id, page: const SizedBox());
    controller.state.value.tabs.add(tab);
    return tab;
  }

  testWidgets('disconnect closes its own tab after selection changes',
      (tester) async {
    final first = _Ffi();
    final second = _Ffi();
    addTab('first', first);
    addTab('second', second);

    final owner = MdMacSessionOwner.find(first.sessionId, first.dialogManager)!;
    expect(owner.selected, isTrue);
    expect(
        MdMacSessionOwner.find(first.sessionId, second.dialogManager), isNull);

    controller.state.value.selected = 1;
    expect(owner.selected, isFalse);
    owner.close();
    expect(controller.widget('first'), isNull);
    expect(controller.widget('second'), isNotNull);
    await tester.pump(const Duration(milliseconds: 110));
  });

  test('a replaced tab with the same key survives a stale reply', () {
    final ffi = _Ffi();
    final tab = addTab('peer', ffi);
    final owner = MdMacSessionOwner.find(ffi.sessionId, ffi.dialogManager)!;
    controller.state.value.tabs.remove(tab);
    final replacement = TabInfo(
      key: tab.key,
      label: tab.label,
      page: const SizedBox(),
    );
    controller.state.value.tabs.add(replacement);

    expect(owner.selected, isFalse);
    owner.close();
    expect(controller.state.value.tabs, [replacement]);
  });
}
