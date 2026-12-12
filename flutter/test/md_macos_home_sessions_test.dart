import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart' as app show isMacOS;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/mydesk/native/md_remote_chrome.dart';
import 'package:flutter_hbb/mydesk/remote/auto_unlock.dart' show MdAutoUnlock;
import 'package:flutter_hbb/mydesk/remote/session_state.dart';
import 'package:flutter_hbb/mydesk/widgets/incoming_banner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  final incomingIds = <int>{11, 22, 33};
  final disconnects = <Object?>[];

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';

  @override
  String mainGetPeerSync({required String id, dynamic hint}) => '';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  Future<String> mainGetConnectStatus({dynamic hint}) async => jsonEncode({
        'status_num': 1,
        'mydesk_incoming': {
          'instance': 'current-service',
          'sessions': [
            for (final id in incomingIds)
              {
                'id': id,
                'peer_id': '$id',
                'name': 'Controller',
                'connection_type': 'remote',
              },
          ],
        },
      });

  @override
  Future<void> mainSetCommon(
      {required String key, required String value, dynamic hint}) async {
    expect(key, 'mydesk-disconnect-incoming');
    final target = jsonDecode(value) as List;
    disconnects.add(target);
    if (target.first == 'current-service') {
      incomingIds.remove(target.last);
    }
  }
}

class _RemoteSession extends Fake implements FFI {
  _RemoteSession(this.id);

  @override
  final String id;
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final closed = false;
  @override
  MdAutoUnlock? get autoUnlock => null;
  @override
  late final ffiModel = FfiModel(WeakReference<FFI>(this));
  @override
  late final qualityMonitorModel =
      QualityMonitorModel(WeakReference<FFI>(this));
  @override
  late final shortcutModel = ShortcutModel(WeakReference<FFI>(this));
}

void main() {
  testWidgets('a background tab becomes ready without being selected',
      (tester) async {
    platformFFI.setBindingForTesting(_Binding());
    const channel = MethodChannel('mydesk/remote_chrome');
    final messenger = tester.binding.defaultBinaryMessenger;
    final snapshots = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'snapshot') snapshots.add(call.arguments as Map);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final first = _RemoteSession('123456789');
    final background = _RemoteSession('234567890');
    final controller =
        DesktopTabController(tabType: DesktopTabType.remoteScreen);
    final firstState = MyDeskSessionState();
    final backgroundState = MyDeskSessionState();
    for (final (session, state) in [
      (first, firstState),
      (background, backgroundState),
    ]) {
      UnreadChatCountState.init(session.id);
      addTearDown(() => UnreadChatCountState.delete(session.id));
      controller.state.value.tabs.add(TabInfo(
        key: session.id,
        label: session.id,
        page: RemotePage(
            id: session.id, sessionId: session.sessionId, toolbarState: state),
      ));
    }
    controller.state.value.selected = 1;
    first.ffiModel.waitForFirstImage.value = false;
    firstState.onFirstImage(first, controller);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MdRemoteChromeHost(
        controller: controller,
        windowId: 1,
        child: const SizedBox.expand(),
      ),
    ));

    Map row(_RemoteSession session) => (snapshots.last['tabs'] as List)
        .cast<Map>()
        .singleWhere((tab) => tab['sessionID'] == session.sessionId.toString());

    controller.state.update((state) => state!.selected = 0);
    await tester.pumpAndSettle();
    expect(row(background)['ready'], isNot(true));
    expect(snapshots.last['selected'], first.sessionId.toString());

    background.ffiModel.waitForFirstImage.value = false;
    backgroundState.onFirstImage(background, controller);
    await tester.pumpAndSettle();
    expect(snapshots.last['selected'], first.sessionId.toString());
    expect(row(background)['ready'], isTrue);
    expect(row(first)['ready'], isTrue);
    expect(row(background)['connectedAt'], isA<int>());
  }, skip: !app.isMacOS);

  testWidgets('incoming row and bulk requests close their displayed IDs',
      (tester) async {
    final binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    final incoming = MdIncomingState.instance;
    List<int> shownIds(Map snapshot) => [
          for (final row in (snapshot['sessions'] as List).cast<Map>())
            row['id'] as int,
        ];
    incoming.start();
    try {
      await tester.pump();
      final first = incoming.nativeDeviceGridSessions()!;
      expect(shownIds(first), unorderedEquals([11, 22, 33]));
      final row = {
        'instance': first['instance'],
        'ids': [22],
      };
      await incoming.disconnectDeviceGridSessions(
          {...row, 'instance': 'old-service'}, () async => false);
      await incoming.disconnectDeviceGridSessions(row, () async => true);
      expect(binding.disconnects, isEmpty);
      await incoming.disconnectDeviceGridSessions(row, () async => false);
      expect(binding.disconnects, [
        ['current-service', 22],
      ]);
      expect(binding.incomingIds, {11, 33});

      await tester.pump(const Duration(seconds: 2));
      final remaining = incoming.nativeDeviceGridSessions()!;
      expect(shownIds(remaining), unorderedEquals([11, 33]));
      binding.incomingIds.add(44);
      await tester.pump(const Duration(seconds: 2));
      final bulk = {
        'instance': remaining['instance'],
        'ids': shownIds(remaining),
      };
      await incoming.disconnectDeviceGridSessions(bulk, () async => false);
      expect(
          binding.disconnects.skip(1),
          unorderedEquals([
            ['current-service', 11],
            ['current-service', 33],
          ]));
      expect(binding.incomingIds, {44});
    } finally {
      incoming.dispose();
    }
  });
}
