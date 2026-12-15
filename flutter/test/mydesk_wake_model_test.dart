import 'package:flutter_hbb/mydesk/wake/wake_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('wake credentials require HTTPS except on loopback', () {
    for (final url in [
      'https://desk.example.com',
      'http://localhost:8080',
      'http://127.0.0.1',
      'http://[::1]:8080',
    ]) {
      expect(mdWakeApiAllowed(Uri.parse(url)), isTrue, reason: url);
    }
    for (final url in [
      'http://desk.example.com',
      'http://192.168.1.1',
      'http://localhost.example.com',
      'http://localhost@desk.example.com',
      'https://admin.rustdesk.com',
    ]) {
      expect(mdWakeApiAllowed(Uri.parse(url)), isFalse, reason: url);
    }
  });

  test('a pending or unclaimed agent job stays in sending', () {
    expect(mdWakeAgentResult([]), MdWakeState.sending);
    expect(
      mdWakeAgentResult([
        {'sent': false},
        {'sent': null},
      ]),
      MdWakeState.sending,
    );
    expect(
      mdWakeAgentResult([
        {'sent': false},
        {'sent': true},
      ]),
      MdWakeState.waitingOnline,
    );
    expect(
      mdWakeAgentResult([
        {'sent': false},
      ]),
      MdWakeState.failed,
    );
  });
}
