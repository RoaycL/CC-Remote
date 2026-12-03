import 'package:flutter_hbb/mydesk/lan/session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('session distinguishes verified LAN, unverified LAN and stock transport',
      () {
    final session = MyDeskLanSession();
    session.connectionReady('LAN (unverified)');
    expect(session.isLan, isTrue);
    expect(session.unverified, isTrue);
    session.connectionReady('LAN');
    expect(session.isLan, isTrue);
    expect(session.unverified, isFalse);
    session.connectionReady('TCP');
    expect(session.isLan, isFalse);
  });

  test('consent is explicit and applies to the selected attempt', () async {
    final session = MyDeskLanSession();
    final replies = <String>[];
    Future<void> reply(String value) async => replies.add(value);
    session.requireConfirmation('attempt-1', reply);
    session.requireConfirmation('attempt-2', reply);
    expect(replies, isEmpty);
    await session.decide('unrelated', allow: true);
    await session.decide('attempt-1', allow: false);
    await session.decide('attempt-2', allow: true);
    await session.decide('attempt-2', allow: true);
    expect(replies, ['attempt-1:cancel', 'attempt-2:continue']);
    expect(session.pendingRequests, isEmpty);
    session.requireConfirmation('attempt-3', reply);
    session.reset();
    expect(session.pendingRequests, isEmpty);
  });
}
