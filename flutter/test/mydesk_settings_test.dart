import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show bool2option;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/settings/settings.dart';
import 'package:flutter_test/flutter_test.dart';

class _SettingsBinding extends Fake implements RustdeskImpl {
  final options = <String, String>{};
  final local = <String, String>{
    kShortcutLocalConfigKey: jsonEncode({
      'enabled': true,
      'bindings': kDefaultShortcutBindings,
    }),
  };
  List<String> proxy = ['socks5://proxy.example:1080', '', ''];

  @override
  bool isDisableSettings({dynamic hint}) => false;

  @override
  bool isDisableInstallation({dynamic hint}) => false;

  @override
  bool isCustomClient({dynamic hint}) => false;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;

  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  bool mainIsInstalled({dynamic hint}) => false;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  bool mainCurrentIsWayland({dynamic hint}) => false;

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';

  @override
  String mainGetOptionSync({required String key, dynamic hint}) =>
      options[key] ?? '';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async =>
      mainGetOptionSync(key: key);

  @override
  Future<void> mainSetOption({
    required String key,
    required String value,
    dynamic hint,
  }) async {
    options[key] = value;
  }

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      local[key] ?? '';

  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) =>
      kKeyMapMode;

  @override
  Future<String> mainGetOptions({dynamic hint}) async => jsonEncode(options);

  @override
  Future<String> mainGetApiServer({dynamic hint}) async =>
      'https://api.example';

  @override
  Future<String> mainGetLangs({dynamic hint}) async => '[["zh-cn","简体中文"]]';

  @override
  Future<List<String>> mainGetSocks({dynamic hint}) async => proxy;

  @override
  Future<void> mainSetSocks({
    required String proxy,
    required String username,
    required String password,
    dynamic hint,
  }) async {
    this.proxy = [proxy, username, password];
  }

  @override
  String translate({
    required String name,
    required String locale,
    dynamic hint,
  }) =>
      name;
}

Future<void> _open(
  WidgetTester tester, {
  MdSettingsTab tab = MdSettingsTab.general,
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(platform: platform),
    home: Scaffold(
      body: Builder(builder: (context) {
        return TextButton(
          onPressed: () => showMdSettings(context, tab: tab),
          child: const Text('打开设置'),
        );
      }),
    ),
  ));
  await tester.tap(find.text('打开设置'));
  await tester.pumpAndSettle();
}

void main() {
  late _SettingsBinding binding;
  setUp(() {
    binding = _SettingsBinding();
    platformFFI.setBindingForTesting(binding);
  });

  testWidgets('all four tabs show their settings in the same modal',
      (tester) async {
    await _open(tester);

    expect(find.text('设置'), findsOneWidget);
    expect(find.text('保持唤醒'), findsOneWidget);
    expect(find.text('界面'), findsOneWidget);

    await tester.tap(find.text('安全'));
    await tester.pumpAndSettle();
    expect(find.text('连接验证'), findsOneWidget);
    expect(find.text('远程权限'), findsOneWidget);

    await tester.tap(find.text('键盘'));
    await tester.pumpAndSettle();
    expect(find.text('快捷键行为'), findsOneWidget);
    expect(find.text('功能快捷键'), findsOneWidget);
    expect(find.text('编辑'), findsWidgets);
    expect(find.text('还原默认按键'), findsOneWidget);
    expect(find.text('远控按键映射'), findsOneWidget);

    await tester.tap(find.text('网络'));
    await tester.pumpAndSettle();
    expect(find.text('代理设置'), findsOneWidget);
    expect(find.text('服务器设置'), findsOneWidget);
    expect(find.text('直接 IP 访问'), findsOneWidget);
    expect(find.text('从账号同步'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭设置'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('security permission switches write upstream options',
      (tester) async {
    await _open(tester,
        tab: MdSettingsTab.security, platform: TargetPlatform.windows);

    final fileTransfer = find
        .ancestor(
          of: find.text('允许文件传输'),
          matching: find.byType(Row),
        )
        .first;
    final toggle =
        find.descendant(of: fileTransfer, matching: find.byType(Switch));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(binding.options[kOptionEnableFileTransfer],
        bool2option(kOptionEnableFileTransfer, false));
    expect(tester.widget<Switch>(toggle).value, isFalse);
  });

  testWidgets('network preserves a server draft and clears a configured proxy',
      (tester) async {
    await _open(tester,
        tab: MdSettingsTab.network, platform: TargetPlatform.linux);
    await tester.enterText(
        find.widgetWithText(TextField, 'ID 服务器'), 'draft.example');

    await tester.tap(find.text('常规'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('网络'));
    await tester.pumpAndSettle();
    expect(find.text('draft.example'), findsOneWidget);

    await tester.tap(find.text('代理选项 ▾'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CheckedPopupMenuItem<bool>>(
            find.widgetWithText(
                CheckedPopupMenuItem<bool>, '配置 SOCKS5 / HTTP(S) 代理…'),
          )
          .checked,
      isTrue,
    );
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<bool>, '不使用代理'),
    );
    await tester.pumpAndSettle();
    expect(binding.proxy, ['', '', '']);
  });
}
