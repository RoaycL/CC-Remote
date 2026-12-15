import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/devices.dart';
import 'package:flutter_hbb/mydesk/home.dart';
import 'package:flutter_hbb/mydesk/pages/all_devices_page.dart';
import 'package:flutter_hbb/mydesk/widgets/home_tools.dart';
import 'package:flutter_hbb/mydesk/widgets/incoming_banner.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  bool isDisableSettings({dynamic hint}) => false;

  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  String mainGetAppNameSync({dynamic hint}) => 'MyDesk';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  Future<String> mainGetApiServer({dynamic hint}) async => '';

  @override
  Future<String> mainGetConnectStatus({dynamic hint}) async =>
      '{"status_num":1}';

  @override
  Future<void> mainLoadRecentPeers({dynamic hint}) async {}

  @override
  Future<void> mainLoadFavPeers({dynamic hint}) async {}

  @override
  Future<void> queryOnlines({required List<String> ids, dynamic hint}) async {}
}

void main() {
  setUpAll(() async {
    isTest = true;
    desktopType = DesktopType.main;
    platformFFI.setBindingForTesting(_Binding());
    await initGlobalFFI();
  });

  tearDown(() {
    gFFI.dialogManager.dismissAll();
    gFFI.userModel.userName.value = '';
  });

  testWidgets('全部设备 shows the login screen and switches live with the account',
      (tester) async {
    gFFI.favoritePeersModel.peers = [
      Peer.fromJson({'id': '100', 'alias': 'Saved device'}),
    ];
    try {
      await tester.pumpWidget(MaterialApp(
        navigatorKey: globalKey,
        theme: MyTheme.lightTheme,
        home: const Scaffold(body: MyDeskHome()),
      ));
      await tester.tap(find.text('全部设备'));
      await tester.pumpAndSettle();

      final page = find.byType(AllDevicesPage);
      final login = find.descendant(of: page, matching: find.text('立即登录'));
      expect(find.descendant(of: page, matching: find.text('全部设备')),
          findsOneWidget);
      expect(login, findsOneWidget);
      expect(find.descendant(of: page, matching: find.text('Saved device')),
          findsNothing);

      await tester.tap(login);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(2));
      gFFI.dialogManager.dismissAll();
      await tester.pumpAndSettle();

      gFFI.userModel.userName.value = '15200000085';
      await tester.pumpAndSettle();
      expect(login, findsNothing);
      expect(find.descendant(of: page, matching: find.text('Saved device')),
          findsOneWidget);

      gFFI.userModel.userName.value = '';
      await tester.pumpAndSettle();
      expect(login, findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      MdDevices.instance.stop();
      MdIncomingState.instance.dispose();
      gFFI.favoritePeersModel.peers = [];
    }
  });

  for (final glass in [false, true]) {
    testWidgets('账号 popover switches live and dismisses outside (glass=$glass)',
        (tester) async {
      var accountOpened = false;
      await tester.pumpWidget(MaterialApp(
        navigatorKey: globalKey,
        theme: MyTheme.lightTheme,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: MdHomeTools(
              glass: glass,
              onAccount: () => accountOpened = true,
              onDevices: () {},
            ),
          ),
        ),
      ));

      final account = find.byTooltip('账号');
      await tester.tap(account);
      await tester.pumpAndSettle();
      expect(find.text('立即登录'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsNWidgets(glass ? 2 : 0));
      await tester.tapAt(const Offset(20, 300));
      await tester.pumpAndSettle();
      expect(find.text('立即登录'), findsNothing);

      await tester.tap(account);
      await tester.pumpAndSettle();
      gFFI.userModel.userName.value = '15200000085';
      await tester.pumpAndSettle();
      expect(find.text('立即登录'), findsNothing);
      expect(find.text('152******85'), findsOneWidget);
      expect(find.byTooltip('退出登录'), findsOneWidget);
      expect(find.text('我的设备 0 台'), findsOneWidget);
      await tester.tap(find.text('个人中心'));
      await tester.pumpAndSettle();
      expect(accountOpened, isTrue);
      expect(find.text('个人中心'), findsNothing);

      await tester.tap(find.byTooltip('设置菜单'));
      await tester.pumpAndSettle();
      expect(find.text('服务器设置'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsNWidgets(glass ? 2 : 0));
      expect(tester.takeException(), isNull);
    });
  }
}
