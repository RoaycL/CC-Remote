import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/widgets/incoming_banner.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestIncomingBinding extends Fake implements RustdeskImpl {
  String instance = 'srv-1';
  bool includeSnapshot = true;
  int videoConnCount = 0;
  List<Map<String, Object>> sessions = [];
  final List<String> sentDisconnects = [];

  String get _statusJson {
    final map = <String, Object>{
      'status_num': 1,
      'video_conn_count': videoConnCount,
    };
    if (includeSnapshot) {
      map['mydesk_incoming'] = {
        'instance': instance,
        'sessions': sessions,
      };
    }
    return jsonEncode(map);
  }

  @override
  Future<String> mainGetConnectStatus({dynamic hint}) async => _statusJson;

  @override
  Future<void> mainSetCommon(
      {required String key, required String value, dynamic hint}) async {
    if (key == 'mydesk-disconnect-incoming') {
      sentDisconnects.add(value);
    }
  }
}

void main() {
  testWidgets(
      'incoming banner and expanded view match grouping, icons, fallback, and collapse',
      (tester) async {
    final binding = _TestIncomingBinding();
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();
    gFFI.favoritePeersModel.peers = [
      Peer.fromJson({
        'id': '100000001',
        'hostname': 'Micor Star',
        'platform': 'Windows',
      }),
      Peer.fromJson({
        'id': '100000002',
        'hostname': 'Unknown Host',
        'platform': '',
      }),
    ];

    final incoming = MdIncomingState.instance;
    try {
      // 1. Compact sidebar banner & expand/collapse.
      binding.sessions = [
        {
          'id': 1,
          'peer_id': '100000001',
          'name': 'Micor Star',
          'connection_type': 'remote',
        },
      ];
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: IncomingBanner())),
      );
      await tester.pump();

      expect(find.text('本机被控中'), findsOneWidget);
      expect(find.text('当前有 1 台设备正在控制此电脑'), findsOneWidget);
      expect(find.byIcon(Icons.open_in_full_rounded), findsOneWidget);

      await tester.tap(find.text('本机被控中'));
      await tester.pump();
      expect(incoming.expanded, isTrue);

      // 2. Expanded view: account device only ("本账号设备" shown, "其他设备" hidden).
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: BeingControlledView())),
      );
      await tester.pump();

      expect(find.text('本机被控中'), findsOneWidget);
      expect(find.text('当前有 1 台设备正在控制此电脑'), findsOneWidget);
      expect(find.text('断开所有远控'), findsOneWidget);
      expect(find.text('本账号设备'), findsOneWidget);
      expect(find.text('其他设备'), findsNothing);
      expect(find.text('Micor Star'), findsOneWidget);
      expect(find.text('远程控制'), findsOneWidget);
      expect(find.textContaining('连接时长 '), findsOneWidget);
      expect(find.text('断开远控'), findsOneWidget);
      expect(find.byIcon(Icons.window), findsOneWidget);
      expect(find.byIcon(Icons.close_fullscreen_rounded), findsOneWidget);

      // 3. Mixed account + non-account + unknown-platform account device.
      binding.sessions = [
        {
          'id': 1,
          'peer_id': '100000001',
          'name': 'Micor Star',
          'connection_type': 'remote',
        },
        {
          'id': 2,
          'peer_id': '100000002',
          'name': 'NoPlatform',
          'connection_type': 'remote',
        },
        {
          'id': 3,
          'peer_id': '999999999',
          'name': 'Guest PC',
          'connection_type': 'remote',
        },
      ];
      await tester.pump(const Duration(seconds: 2));

      expect(find.text('当前有 3 台设备正在控制此电脑'), findsOneWidget);
      expect(find.text('本账号设备'), findsOneWidget);
      expect(find.text('其他设备'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('本账号设备')).dy,
        lessThan(tester.getTopLeft(find.text('其他设备')).dy),
      );
      expect(find.byIcon(Icons.window), findsOneWidget);
      expect(find.byIcon(Icons.devices_rounded), findsNWidgets(2));

      // Disconnect all sends [instance, null].
      await tester.tap(find.text('断开所有远控'));
      await tester.pump();
      expect(binding.sentDisconnects, [jsonEncode(['srv-1', null])]);

      // 4. Non-account device only ("其他设备" shown, "本账号设备" hidden).
      binding.sessions = [
        {
          'id': 3,
          'peer_id': '999999999',
          'name': 'Guest PC',
          'connection_type': 'remote',
        },
      ];
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('本账号设备'), findsNothing);
      expect(find.text('其他设备'), findsOneWidget);

      // 5. Fallback card when server has no snapshot.
      binding.includeSnapshot = false;
      binding.videoConnCount = 2;
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('当前有 2 台设备正在控制此电脑'), findsOneWidget);
      expect(find.text('2 台远程设备正在控制此电脑'), findsOneWidget);
      expect(find.text('请在连接管理窗口中管理连接'), findsOneWidget);
      expect(find.text('断开所有远控'), findsNothing);

      // 6. Auto-collapse when count drops to 0.
      binding.videoConnCount = 0;
      await tester.pump(const Duration(seconds: 2));
      expect(incoming.count, 0);
      expect(incoming.expanded, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox());
      incoming.dispose();
    }
  });
}
