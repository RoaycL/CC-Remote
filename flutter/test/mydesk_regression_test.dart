import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/pages/all_devices_page.dart';
import 'package:flutter_hbb/mydesk/widgets/incoming_banner.dart';
import 'package:flutter_test/flutter_test.dart';

class _IncomingBinding extends Fake implements RustdeskImpl {
  String instance = 'server';
  List<int> ids = [];
  String peerName = 'Peer';
  Completer<String>? delayedStatus;
  int requests = 0;

  String get status => jsonEncode({
        'status_num': 1,
        'mydesk_incoming': {
          'instance': instance,
          'sessions': [
            for (final id in ids)
              {
                'id': id,
                'peer_id': '10000000$id',
                'name': '$peerName $id',
                'connection_type': 'remote',
              },
          ],
        },
      });

  @override
  Future<String> mainGetConnectStatus({dynamic hint}) async {
    requests++;
    return await delayedStatus?.future ?? status;
  }

  @override
  Future<void> mainSetCommon(
      {required String key, required String value, dynamic hint}) async {
    throw StateError('Could not send disconnect');
  }
}

void main() {
  testWidgets('incoming polls only notify on visible state changes',
      (tester) async {
    final binding = _IncomingBinding();
    platformFFI.setBindingForTesting(binding);
    final incoming = MdIncomingState.instance;
    var notifications = 0;
    incoming.addListener(() => notifications++);
    try {
      incoming.start();
      await tester.pump();
      expect(notifications, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(notifications, 1);

      final delayed = Completer<String>();
      binding.delayedStatus = delayed;
      await tester.pump(const Duration(seconds: 4));
      expect(binding.requests, 3);
      binding.ids = [1, 2];
      binding.delayedStatus = null;
      delayed.complete(binding.status);
      await tester.pump();
      expect(incoming.count, 2);
      expect(notifications, 2);
      await tester.pump(const Duration(seconds: 2));
      expect(notifications, 2);

      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: BeingControlledView())),
      );
      binding.peerName = 'Renamed peer';
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Renamed peer 1'), findsOneWidget);

      const error = '无法发送断开请求，请重试或使用连接管理窗口';
      await tester.tap(find.text('断开远控').first);
      await tester.pump();
      expect(find.text(error), findsOneWidget);

      binding.ids = [2];
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(error), findsNothing);
      expect(find.text('Renamed peer 2'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      incoming.dispose();
    }
  });

  testWidgets('short device names leave the trailing actions at the card edge',
      (tester) async {
    final peer = Peer.fromJson(
        {'id': '100000001', 'alias': 'Mac', 'platform': 'Mac OS'});
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: AllDevicesPage(
        peers: [peer],
        grouped: false,
        onOpen: (_) {},
      )),
    ));

    final info = tester.getRect(find.byIcon(Icons.info_outline_rounded));
    final chevronIcon = find.byIcon(Icons.chevron_right_rounded);
    final chevron = tester.getRect(chevronIcon);
    final card = tester.getRect(find.ancestor(
      of: chevronIcon,
      matching: find.byWidgetPredicate(
        (widget) => widget is Container && widget.child is Row,
      ),
    ));
    expect(chevron.right, card.right - 16 - 1); // The card border adds 1 px.
    expect(chevron.left - info.right, 8);
  });
}
