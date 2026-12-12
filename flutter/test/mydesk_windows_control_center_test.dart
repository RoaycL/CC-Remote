import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart'
    show SessionID, globalKey, initGlobalFFI, isTest;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/mydesk/i18n/i18n.dart';
import 'package:flutter_hbb/mydesk/remote/control_center_menu.dart';
import 'package:flutter_hbb/mydesk/remote/session_state.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  final temporaryReconnects = <SessionID>[];
  final persistentReconnects = <SessionID>[];

  @override
  Future<void> sessionReconnectWithTemporaryRelay(
      {required SessionID sessionId, dynamic hint}) async {
    temporaryReconnects.add(sessionId);
  }

  @override
  Future<void> sessionReconnect(
      {required SessionID sessionId,
      required bool forceRelay,
      dynamic hint}) async {
    persistentReconnects.add(sessionId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #translate => invocation.namedArguments[#name],
        #mainGetInputSource => 'Input source 1',
        #peerGetSessionsCount => 1,
        #getLocalFlutterOption ||
        #mainGetBuildinOption ||
        #mainGetLocalOption ||
        #mainGetPeerOptionSync ||
        #mainGetUserDefaultOption ||
        #mainGetDisplays ||
        #sessionGetCommonSync ||
        #sessionGetReverseMouseWheelSync =>
          '',
        #isDisableAb ||
        #isDisableAccount ||
        #isDisableGroupPanel ||
        #mainCurrentIsWayland ||
        #mainHasFileClipboard ||
        #sessionGetToggleOptionSync ||
        #sessionIsKeyboardModeSupported =>
          false,
        #versionToNumber =>
          (invocation.namedArguments[#v] as String).split('.').fold(
              0, (version, part) => version * 1000 + (int.tryParse(part) ?? 0)),
        #sessionGetViewStyle ||
        #sessionGetKeyboardMode ||
        #sessionGetImageQuality ||
        #sessionGetFlutterOption ||
        #sessionGetOption =>
          Future<String?>.value(),
        #sessionGetCustomImageQuality => Future<Int32List?>.value(),
        #mainIsUsingPublicServer => Future<bool>.value(false),
        #sessionSendMouse => Future<void>.value(),
        _ => super.noSuchMethod(invocation),
      };
}

int _relayActionId(Iterable<Map<String, Object?>> rows) {
  final row = rows.singleWhere((item) => item['label'] == 'Use secure relay');
  expect(row['enabled'], isTrue);
  expect(row['subtitle'], contains('Applies to this session only.'));
  return row['id'] as int;
}

void main() {
  final binding = _Binding();
  late FFI ffi;
  late MyDeskSessionState session;

  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(binding);
    await initGlobalFFI();
  });

  setUp(() {
    binding.temporaryReconnects.clear();
    binding.persistentReconnects.clear();
    MdI18n.override = MdLang.en;
    ffi = FFI(null)..id = '123456789';
    ffi.ffiModel.pi
      ..hostname = 'Relay test peer'
      ..platform = kPeerPlatformWindows
      ..version = '1.5.5';
    initSharedStates(ffi.id);
    ConnectionTypeState.init(ffi.id);
    ConnectionTypeState.find(ffi.id)
      ..setDirect(true)
      ..setSecure(true)
      ..setStreamType('TCP');
    session = MyDeskSessionState();
  });

  tearDown(() {
    ffi.dialogManager.dismissAll();
    ConnectionTypeState.delete(ffi.id);
    removeSharedStates(ffi.id);
    MdI18n.override = null;
  });
  tearDownAll(() => isTest = false);

  Future<BuildContext> mount(WidgetTester tester) async {
    const body = SizedBox();
    await tester.pumpWidget(MaterialApp(navigatorKey: globalKey, home: body));
    return tester.element(find.byWidget(body));
  }

  testWidgets('WinUI secure relay reconnects only the current session',
      (tester) async {
    final handled = await showMdWindowsControlCenter(
      await mount(tester),
      ffi,
      session,
      current: () => true,
      present: (state) async {
        final groups = (state['groups'] as List).cast<Map<String, Object?>>();
        final tools = groups.singleWhere((group) => group['title'] == 'Tools');
        final rows = (tools['items'] as List).cast<Map<String, Object?>>();
        return (available: true, value: _relayActionId(rows));
      },
      pick: (_) async => null,
      confirmLock: (_) async => fail('Unexpected lock action'),
      canSendClipboard: () => false,
    );

    expect(handled, isTrue);
    expect(binding.persistentReconnects, isEmpty);
    expect(binding.temporaryReconnects, [ffi.sessionId]);
  });

  testWidgets('Windows Control Center fallback uses the same relay scope',
      (tester) async {
    await showMdRemoteControlMenu(
      await mount(tester),
      ffi,
      session,
      current: () => true,
      present: (menu) async {
        final quality = menu.singleWhere((item) => item['label'] == 'Quality');
        final rows = (quality['children'] as List).cast<Map<String, Object?>>();
        return _relayActionId(rows);
      },
    );

    expect(binding.persistentReconnects, isEmpty);
    expect(binding.temporaryReconnects, [ffi.sessionId]);
  }, skip: !isWindows);
}
