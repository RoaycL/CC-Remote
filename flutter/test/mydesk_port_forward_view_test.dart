import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show isTest;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/i18n/i18n.dart';
import 'package:flutter_hbb/mydesk/tools/port_forward_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

const _peer = '123456789';
const _nameKey = 'mydesk-port-forward-names';

class _Binding extends Fake implements RustdeskImpl {
  final rules = <List<Object>>[
    [18080, 'localhost', 80],
  ];
  Map<String, String> names = {'18080': 'Old rule'};
  final commands = <Map<String, dynamic>>[];
  void Function()? beforeEdit;

  @override
  String mainGetPeerSync({required String id, dynamic hint}) => jsonEncode({
        'port_forwards': rules,
        'options': {_nameKey: jsonEncode(names)},
      });

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      key == _nameKey ? jsonEncode(names) : '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  Future<String> mainGetCommon({required String key, dynamic hint}) async {
    const prefix = 'md-native-port-forward-session:';
    expect(key, startsWith(prefix));
    final command =
        jsonDecode(key.substring(prefix.length)) as Map<String, dynamic>;
    commands.add(command);
    beforeEdit?.call();
    final rule = <Object>[
      command['localPort'] as int,
      command['remoteHost'] as String,
      command['remotePort'] as int,
    ];
    final nameKey = '${rule.first}';
    if (command['op'] == 'create') {
      rules.add(rule);
      names[nameKey] = command['name'] as String;
    } else {
      final index = rules.indexWhere((entry) => listEquals(entry, rule));
      if (index < 0) return '{"error":"stale"}';
      rules.removeAt(index);
      names.remove(nameKey);
    }
    return '{"ok":true}';
  }
}

void main() {
  late _Binding binding;
  late FFI ffi;

  setUp(() {
    isTest = true;
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    ffi = FFI(const Uuid().v4obj());
    MdI18n.override = MdLang.zhCN;
  });

  tearDown(() {
    isTest = false;
    ConnectionTypeState.delete(_peer);
    MdI18n.override = null;
  });

  Widget view([FFI? session]) =>
      MdPortForwardView(ffi: session ?? ffi, id: _peer);

  Widget home([FFI? session]) =>
      MaterialApp(home: Material(child: view(session)));

  Future<void> fillAddForm(WidgetTester tester) async {
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'New rule');
    await tester.enterText(fields.at(1), '19000');
    await tester.enterText(fields.at(3), '8080');
  }

  testWidgets('a stale delete sends the displayed target and shows a failure',
      (tester) async {
    await tester.pumpWidget(home());
    expect(find.text('Old rule'), findsOneWidget);

    binding.beforeEdit = () {
      binding.rules[0] = [18080, 'other.localhost', 443];
      binding.names['18080'] = 'Replacement rule';
    };
    await tester.tap(find.text('删除'));
    await tester.pump();

    expect(binding.commands.single, {
      'sessionId': ffi.sessionId.toString(),
      'op': 'delete',
      'localPort': 18080,
      'remoteHost': 'localhost',
      'remotePort': 80,
    });
    expect(binding.rules, [
      [18080, 'other.localhost', 443],
    ]);
    expect(binding.names, {'18080': 'Replacement rule'});
    expect(find.text('Replacement rule'), findsOneWidget);
    expect(find.text('操作失败'), findsOneWidget);
  });

  testWidgets('create saves the name with the rule and edits reread config',
      (tester) async {
    await tester.pumpWidget(home());
    await fillAddForm(tester);
    binding.rules.add([18443, 'localhost', 443]);
    binding.names['18443'] = 'Main window rule';
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(binding.commands.single, {
      'sessionId': ffi.sessionId.toString(),
      'op': 'create',
      'localPort': 19000,
      'remoteHost': 'localhost',
      'remotePort': 8080,
      'name': 'New rule',
    });
    expect(find.text('New rule'), findsOneWidget);
    expect(find.text('Main window rule'), findsOneWidget);

    await tester.tap(find.text('删除').last);
    await tester.pump();

    expect(find.text('New rule'), findsNothing);
    expect(find.text('Main window rule'), findsOneWidget);
    expect(find.text('操作失败'), findsNothing);
  });

  testWidgets('a form cannot submit to a replacement session', (tester) async {
    await tester.pumpWidget(home());
    await fillAddForm(tester);
    await tester.pumpWidget(home(FFI(const Uuid().v4obj())));
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(binding.commands, isEmpty);
    expect(find.text('New rule'), findsNothing);
  });

  testWidgets('refreshing an open rule view updates the row in place',
      (tester) async {
    final refresh = ValueNotifier(0);
    addTearDown(refresh.dispose);
    for (var i = 1; i < 30; i++) {
      binding.rules.add([18080 + i, 'localhost', 80]);
      binding.names['${18080 + i}'] = 'Rule $i';
    }
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: MdPortForwardRefresh(notifier: refresh, child: view()),
      ),
    ));
    await tester.drag(find.byType(ListView), const Offset(0, -480));
    await tester.pumpAndSettle();
    final oldRow = find.text('Rule 15').hitTestable();
    final oldPosition = tester.getTopLeft(oldRow);

    binding.rules[15] = [18095, 'other.localhost', 443];
    binding.names['18095'] = 'Replacement rule';
    refresh.value++;
    await tester.pump();

    expect(oldRow, findsNothing);
    final replacement = find.text('Replacement rule').hitTestable();
    expect(tester.getTopLeft(replacement), oldPosition);
    expect(find.text('other.localhost'), findsOneWidget);
  });
}
