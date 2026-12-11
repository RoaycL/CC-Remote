import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/settings/settings_proxy_macos.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
}

Future<void> _openNetwork(WidgetTester tester, MdProxySave save) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          onPressed: () => showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('Network'),
              actions: [
                TextButton(
                  onPressed: () => showMdMacProxy(
                    context,
                    const ['localhost:1080', '', ''],
                    parentSettings: false,
                    maxPasswordLength: 32,
                    save: save,
                  ),
                  child: const Text('Proxy settings'),
                ),
              ],
            ),
          ),
          child: const Text('Settings'),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('Settings'));
  await tester.pumpAndSettle();
}

Future<void> _openProxy(WidgetTester tester) async {
  await tester.tap(find.text('Proxy settings'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => platformFFI.setBindingForTesting(_Binding()));

  testWidgets('narrow Network proxy cancels by button and by Escape',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 360));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var saves = 0;
    await _openNetwork(tester, (_, __, ___) async {
      saves++;
      return '';
    });

    await _openProxy(tester);
    final fields = find.byType(TextField);
    expect(tester.widget<TextField>(fields.last).obscureText, isTrue);
    await tester.enterText(fields.first, 'edited.invalid:1080');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Network'), findsOneWidget);
    expect(find.text('Socks5/Http(s) Proxy'), findsNothing);

    await _openProxy(tester);
    expect(tester.widget<TextField>(fields.first).controller?.text,
        'localhost:1080');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Network'), findsOneWidget);
    expect(find.text('Socks5/Http(s) Proxy'), findsNothing);
    expect(saves, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('proxy validation keeps the edits until a confirmed save',
      (tester) async {
    final attempts = <(String, String, String)>[];
    await _openNetwork(tester, (proxy, username, password) async {
      attempts.add((proxy, username, password));
      return attempts.length == 1 ? 'Invalid proxy address' : '';
    });
    await _openProxy(tester);
    final fields = find.byType(TextField);
    await tester.enterText(fields.first, ' invalid ');
    await tester.enterText(fields.at(1), ' sample ');
    await tester.enterText(fields.last, ' test ');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Invalid proxy address'), findsOneWidget);
    expect(
        tester.widget<TextField>(fields.first).controller?.text, ' invalid ');

    await tester.enterText(fields.first, ' http://localhost:8080 ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(attempts, [
      ('invalid', 'sample', 'test'),
      ('http://localhost:8080', 'sample', 'test'),
    ]);
    expect(find.text('Network'), findsOneWidget);
    expect(find.text('Socks5/Http(s) Proxy'), findsNothing);
  });
}
