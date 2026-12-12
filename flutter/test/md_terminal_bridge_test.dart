import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/pages/terminal_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/terminal_model.dart';
import 'package:flutter_hbb/mydesk/native/md_terminal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

const _channel = MethodChannel('mydesk/terminal');
const _codec = StandardMethodCodec();

class _FixtureFFI implements FFI {
  @override
  String id = 'fixture';
  @override
  bool closed = false;
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final dialogManager = OverlayDialogManager();
  @override
  late final ffiModel = FfiModel(WeakReference(this))..pi.platform = 'Windows';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Terminal extends TerminalModel {
  _Terminal(int id) : super(_FixtureFFI(), id);

  final pasted = <String>[];

  @override
  Future<void> pasteText(String data) async => pasted.add(data);

  void opened() => handleTerminalResponse({
        'type': 'opened',
        'terminal_id': terminalId,
        'success': true,
      });
}

class _Page extends TerminalPage {
  _Page(DesktopTabController tabs, this.terminalModel)
      : super(
          id: terminalModel.id,
          password: null,
          tabController: tabs,
          isSharedPassword: null,
          terminalId: terminalModel.terminalId,
          tabKey: '${terminalModel.id}_${terminalModel.terminalId}',
        );

  @override
  final _Terminal terminalModel;
}

Future<bool> _action(String tabKey, String action, {Object? commandId}) async {
  final response = Completer<ByteData?>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    _channel.name,
    _codec.encodeMethodCall(MethodCall('action', {
      'tabKey': tabKey,
      'action': action,
      'commandId': commandId,
    })),
    response.complete,
  );
  return _codec.decodeEnvelope((await response.future)!) == true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late DesktopTabController tabs;
  late _Page first;
  late _Page second;
  late List<Map<dynamic, dynamic>> snapshots;
  late MdTerminalBridge bridge;

  setUp(() async {
    snapshots = [];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method != 'detach') snapshots.add(call.arguments as Map);
      return true;
    });
    tabs = DesktopTabController(tabType: DesktopTabType.terminal);
    first = _Page(tabs, _Terminal(1));
    second = _Page(tabs, _Terminal(2));
    tabs.state.value.tabs.addAll([
      TabInfo(key: first.tabKey, label: '1', page: first),
      TabInfo(key: second.tabKey, label: '2', page: second),
    ]);
    bridge = MdTerminalBridge(tabs, isBlocked: (_) => false);
    expect(await bridge.attach(), isTrue);
  });

  tearDown(() {
    bridge.dispose();
    first.terminalModel.dispose();
    second.terminalModel.dispose();
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('inserts only a known command into the selected opened terminal',
      () async {
    expect(snapshots.last['status'], 'connecting');
    expect(await _action(first.tabKey, 'insertCommand', commandId: 'dir'),
        isFalse);
    first.terminalModel.opened();
    second.terminalModel.opened();
    expect(snapshots.last['status'], 'connected');
    tabs.state.update((state) => state!.selected = 1);
    expect(await _action(first.tabKey, 'insertCommand', commandId: 'dir'),
        isFalse);
    expect(await _action(second.tabKey, 'insertCommand', commandId: 'dir\r\n'),
        isFalse);
    expect(await _action(second.tabKey, 'insertCommand', commandId: 'dir'),
        isTrue);
    expect(first.terminalModel.pasted, isEmpty);
    expect(second.terminalModel.pasted, ['dir']);
  });

  test('copies and clears the active buffer locally', () async {
    final copies = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    final output = <String>[];
    first.terminalModel.terminal
      ..onOutput = output.add
      ..write('first buffer');
    second.terminalModel.terminal.write('second buffer');
    first.terminalModel.opened();
    expect(await _action(first.tabKey, 'copyOutput'), isTrue);
    expect(copies.single, contains('first buffer'));
    expect(await _action(first.tabKey, 'clear'), isTrue);
    expect(first.terminalModel.terminal.buffer.getText().trim(), isEmpty);
    expect(second.terminalModel.terminal.buffer.getText(),
        contains('second buffer'));
    expect(output, isEmpty);
  });
}
