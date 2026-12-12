import 'dart:async';

import 'package:flutter_hbb/common.dart' show OverlayDialogManager, isWindows;
import 'package:flutter_hbb/mydesk/lan/session.dart';
import 'package:flutter_hbb/mydesk/native/md_native.dart';
import 'package:flutter_hbb/mydesk/widgets/lan_dialog.dart';
import 'package:flutter_test/flutter_test.dart' hide isWindows;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('identity confirmation replaces only its session\'s Connecting alert',
      () async {
    final owner = OverlayDialogManager();
    final lan = MyDeskLanSession();
    final decision = Completer<String>();
    final confirmation = Completer<Object?>();
    final connecting = <String, Completer<Object?>>{};
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(mdNativeChannel, (call) async {
      if (call.method == 'capabilities') return {'alert': true};
      final args = call.arguments as Map;
      if (call.method == 'dismissAlerts') {
        expect(args['ids'], [connecting.keys.first]);
        connecting.values.first.complete({'button': -1});
        return null;
      }
      expect(call.method, 'alert');
      if (args['style'] == 'remote-connecting') {
        return (connecting[args['id'] as String] = Completer<Object?>()).future;
      }
      expect(args['style'], 'lan-unverified');
      expect(args['cancel'], 0);
      return connecting.values.first.isCompleted
          ? {'button': 1}
          : confirmation.future;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(mdNativeChannel, null);
      for (final alert in [confirmation, ...connecting.values]) {
        if (!alert.isCompleted) alert.complete({'button': -1});
      }
    });
    await mdNativeProbeCapabilities();
    Future<MdAlertReply?> connect(OverlayDialogManager owner) => mdNativeAlert(
        title: 'Connecting',
        buttons: ['Cancel'],
        style: 'remote-connecting',
        owner: owner);
    final progress = connect(owner);
    final otherProgress = connect(OverlayDialogManager());

    lan.requireConfirmation(
        'attempt-a', (value) async => decision.complete(value));
    showMdLanUnverified(owner, lan, 'attempt-a', 'peer-a', encrypted: true);

    expect(await decision.future.timeout(const Duration(seconds: 2)),
        'attempt-a:continue');
    expect((await progress)?.button, -1);
    expect(connecting.values.last.isCompleted, isFalse);
    connecting.values.last.complete({'button': 0});
    expect((await otherProgress)?.button, 0);
  }, skip: !isWindows);
}
