import 'package:flutter_hbb/mydesk/relay/relay_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('distinguishes account rejection and an unavailable account service', () {
    expect(isAccountGateFailure(loginRequired, ''), isTrue);
    expect(isAccountGateFailure('error', loginRequired), isTrue);
    expect(isAccountGateFailure(accountServiceUnavailable, ''), isTrue);
    expect(isAccountGateFailure('error', 'Remote desktop is offline'), isFalse);
    expect(isRelayFailure(loginRequired, ''), isFalse);
  });

  test('recognizes stable relay codes without matching display text', () {
    expect(isRelayFailure(relayRequired, ''), isTrue);
    expect(isRelayFailure(relayUnreachable, ''), isTrue);
    expect(isRelayFailure('error', relayRequired), isTrue);
    expect(isRelayFailure('error', relayUnreachable), isTrue);
    expect(
        isRelayFailure('error', 'Failed to connect via relay server'), isFalse);
    expect(isRelayFailure('error', 'Remote desktop is offline'), isFalse);
    expect(isRelayFailure('re-input-password', 'Wrong Password'), isFalse);
  });

  test('writes independent server options and respects per-field locks',
      () async {
    final options = {'key': 'rendezvous-key', 'mydesk-use-public-server': 'Y'};
    final fixed = <String>{};
    final model = RelayModel(
      readOption: (key) async => options[key] ?? '',
      writeOption: (key, value) async {
        options[key] = value;
      },
      optionIsFixed: fixed.contains,
    );
    expect(model.isFixed, isFalse);
    await model.setAddress(' relay.example:21117 ');
    await model.setKey(' relay-key ');
    expect(await model.address, 'relay.example:21117');
    expect(await model.key, 'relay-key');
    expect(options['key'], 'rendezvous-key');
    expect(options['mydesk-use-public-server'], 'Y');

    fixed.add(RelayModel.addressOption);
    expect(model.isFixed, isTrue);
    expect(model.isAddressFixed, isTrue);
    expect(model.isKeyFixed, isFalse);
    await model.setAddress('other.example');
    await model.setKey('');
    expect(await model.address, 'relay.example:21117');
    expect(await model.key, '');
  });
}
