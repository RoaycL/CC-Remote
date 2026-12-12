import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/devices.dart';
import 'package:flutter_hbb/mydesk/pages/account_page.dart';
import 'package:flutter_hbb/mydesk/remote_sessions/remote_sessions.dart';
import 'package:flutter_hbb/mydesk/widgets/login_dialog.dart';
import 'package:flutter_hbb/mydesk/widgets/remote_sessions_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _Binding extends Fake implements RustdeskImpl {
  String token = '';
  String apiServer = 'https://example.com';
  bool unauthorized = false;
  final peerPages = <String>[];
  Future<void>? firstPeerRequest;

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  bool isDisableAb({dynamic hint}) => unauthorized;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => unauthorized;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) {
    if (key == kOptionEnableFlutterHttpOnRust) return 'Y';
    return key == 'access_token' ? token : '';
  }

  @override
  Future<void> mainSetLocalOption(
      {required String key, required String value, dynamic hint}) async {
    if (key == 'access_token') token = value;
  }

  @override
  Future<String> mainGetApiServer({dynamic hint}) async => apiServer;

  @override
  Future<String> mainGetMyId({dynamic hint}) async => '123';

  @override
  Future<String> mainGetUuid({dynamic hint}) async => 'test-uuid';

  @override
  Future<void> mainClearAb({dynamic hint}) async {}

  @override
  Future<void> mainClearGroup({dynamic hint}) async {}

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}

  @override
  Future<void> mainLoadFavPeers({dynamic hint}) async {}

  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async {}

  @override
  Future<void> mainHttpRequest(
      {required String url,
      required String method,
      String? body,
      required String header,
      dynamic hint}) async {
    final uri = Uri.parse(url);
    if (uri.path == '/api/currentUser') {
      expectSync(unauthorized, isTrue);
      expectSync(method, 'post');
      expectSync(jsonDecode(header)['Authorization'], 'Bearer $token');
      return;
    }
    expectSync(uri.path, anyOf('/api/peers', '/api/user/info'));
    expectSync(method, 'get');
    expectSync(jsonDecode(header), {'Authorization': 'Bearer $token'});
    if (uri.path == '/api/peers') {
      peerPages.add(uri.queryParameters['page']!);
      if (peerPages.length == 1) await firstPeerRequest;
    }
  }

  @override
  Future<String?> mainGetHttpStatus({required String url, dynamic hint}) async {
    if (unauthorized) {
      return jsonEncode({'body': '{}', 'headers': {}, 'status_code': 401});
    }
    if (Uri.parse(url).path == '/api/user/info') {
      return jsonEncode({
        'body': jsonEncode({'name': 'alice', 'email': 'alice@example.com'}),
        'headers': {},
        'status_code': 200,
      });
    }
    final page = Uri.parse(url).queryParameters['page'];
    final rows = page == '2'
        ? [
            {
              'id': '300',
              'user_name': 'alice',
              'info': {'device_name': 'Phone', 'os': 'Android'},
            },
          ]
        : [
            {'id': '100', 'user_name': 'alice'},
            {'id': '200', 'user_name': 'bob'},
          ];
    return jsonEncode({
      'body': jsonEncode({'total': 3, 'data': rows}),
      'headers': {},
      'status_code': 200,
    });
  }
}

void main() {
  _registerFormTests();
  testWidgets('Same-account controller shows the device name, not the login',
      (tester) async {
    isTest = true;
    platformFFI.setBindingForTesting(_Binding());
    await initGlobalFFI();
    gFFI.favoritePeersModel.peers = [
      Peer.fromJson({'id': '100', 'alias': 'Favorite', 'hostname': 'PC'}),
      Peer.fromJson({'id': '300', 'hostname': 'Phone'}),
    ];
    String controller(String id) => mdRemoteControllerName(MdRemoteSession(
          id: 'session',
          controllerId: id,
          controllerName: 'alice',
          platform: 'Windows',
          type: 'remote',
          startedAt: DateTime.utc(2026),
          sameAccount: true,
        ));
    expect(controller('100'), 'Favorite');
    expect(controller('300'), 'Phone');
    expect(controller('404'), '404');
  });

  testWidgets('My devices merges own account peers across pages until logout',
      (tester) async {
    final binding = _Binding();
    isTest = true;
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();
    gFFI.favoritePeersModel.peers = [
      Peer.fromJson({'id': '100', 'alias': 'Favorite'}),
      Peer.fromJson({'id': '999', 'alias': 'Local only'}),
    ];

    final devices = MdDevices.instance;
    devices.start();
    try {
      final firstRequest = Completer<void>();
      binding.firstPeerRequest = firstRequest.future;
      gFFI.userModel.userName.value = 'alice';
      await tester.pump();
      binding.token = 'alice-token';
      await tester.pump(const Duration(seconds: 1));
      expect(binding.peerPages, ['1']);
      await devices.refreshAccount();
      firstRequest.complete();
      await tester.pump();

      expect(binding.peerPages, ['1', '2', '1', '2']);
      expect(devices.all.map((p) => p.id), ['100', '999', '300']);
      expect(devices.accountPeers.map((p) => p.id), ['100', '300']);
      expect(mdDisplayName(devices.accountPeers.first), 'Favorite');
      expect(mdDisplayName(devices.byId('100')!), 'Favorite');
      expect(mdDisplayName(devices.byId('300')!), 'Phone');

      await platformFFI.tryHandle({
        'name': 'callback_query_onlines',
        'onlines': '300',
        'offlines': '100',
      });
      expect(devices.sidebar.first.id, '300');
      expect(devices.byId('300')!.online, isTrue);
      expect(devices.accountPeers.where((p) => p.online).single.id, '300');

      binding.token = '';
      gFFI.userModel.userName.value = '';
      await tester.pump();
      expect(devices.all.map((p) => p.id), ['100', '999']);
      expect(devices.accountPeers, isEmpty);
    } finally {
      devices.stop();
    }
  });

  testWidgets('Unauthorized account device fetch validates the login',
      (tester) async {
    final binding = _Binding()
      ..token = 'expired-token'
      ..unauthorized = true;
    isTest = true;
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();

    final devices = MdDevices.instance;
    devices.start();
    try {
      gFFI.userModel.userName.value = 'alice';
      await tester.pump();
      expect(gFFI.userModel.isLogin, isFalse);
      expect(binding.token, isEmpty);
    } finally {
      devices.stop();
    }
  });

  testWidgets('Account page loads the profile and opens web management',
      (tester) async {
    final binding = _Binding()..token = 'alice-token';
    platformFFI.setBindingForTesting(binding);
    final launches = _captureBrowserLaunches(tester);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MdAccountPage(
          username: 'alice',
          devices: [
            Peer.fromJson({'id': '300', 'hostname': 'Phone'})..online = true,
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('alice'), findsOneWidget);
    expect(find.text('alice@example.com'), findsOneWidget);
    expect(find.text('Phone'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);

    await tester.tap(find.text('在网页账号中心管理').first);
    await tester.pumpAndSettle();
    expect(launches, ['https://example.com/_admin/']);
  });

  testWidgets(
      'Registration closes login and stays in the app instead of the browser',
      (tester) async {
    final binding = _Binding()..apiServer = 'https://example.com:8443/rd';
    platformFFI.setBindingForTesting(binding);
    final launches = _captureBrowserLaunches(tester);
    var closed = 0;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      theme: ThemeData(extensions: [ColorThemeExtension.light]),
      home: Scaffold(
        body: MdLoginDialog(
          username: TextEditingController(),
          password: TextEditingController(),
          userFocusNode: FocusNode(),
          usernameMsg: null,
          passwordMsg: null,
          isInProgress: false,
          curOP: ''.obs,
          showUserPass: true,
          onLogin: () {},
          onClose: () => closed++,
          loginOptions: [].obs,
          optionsError: Rxn<Object>(),
          optionsInProgress: false.obs,
          onRetryOptions: () {},
          buildOidc: (_) => const SizedBox.shrink(),
        ),
      ),
    ));
    final loginContext = tester.element(find.text('登录'));
    expect(MyTheme.color(loginContext), ColorThemeExtension.light);
    await tester.tap(find.text('注册'));
    await tester.pump();
    expect(closed, 1);
    expect(launches, isEmpty);
  });
}

void _registerFormTests() {
  testWidgets('register form validates before contacting the server',
      (tester) async {
    final binding = _Binding()..apiServer = '';
    platformFFI.setBindingForTesting(binding);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      theme: ThemeData(extensions: [ColorThemeExtension.light]),
      home: Scaffold(body: Center(child: mdRegisterFormForTest(() {}))),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    // Submit with empty fields: client-side validation reports the username.
    await tester.tap(find.text('注册').last);
    await tester.pump();
    expect(find.text('用户名需为 2–32 个字符'), findsOneWidget);
  });

  test('captcha svg percentages become viewBox numbers', () {
    const svg = '<svg viewBox="0 0 180 56"><rect width="100%" height="100%"/></svg>';
    expect(mdFlutterSafeSvgForTest(svg),
        '<svg viewBox="0 0 180 56"><rect width="180" height="56"/></svg>');
  });
}

List<String> _captureBrowserLaunches(WidgetTester tester) {
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final messenger = tester.binding.defaultBinaryMessenger;
  final launches = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'launch');
    expect(call.arguments['useWebView'], isFalse);
    launches.add(call.arguments['url'] as String);
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return launches;
}
