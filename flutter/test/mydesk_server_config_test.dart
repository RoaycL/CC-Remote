import 'package:flutter_hbb/mydesk/server_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('account settings use the server contract and Unix timestamps', () {
    final config = MdServerConfig.fromJson({
      'id_server': '2001:db8::10',
      'relay_server': '[2001:db8::11]',
      'key': 'test-key',
      'api_server': 'https://account.example/',
      'updated_at': 1700000000,
    });
    expect(config.validate, returnsNormally);
    expect(config.toJson(), {
      'id_server': '[2001:db8::10]:21116',
      'relay_server': '[2001:db8::11]:21117',
      'key': 'test-key',
      'api_server': 'https://account.example',
    });
    expect(config.updatedAt?.millisecondsSinceEpoch, 1700000000000);
  });

  test('a blank account URL preserves the local endpoint during sync', () {
    final local = MdServerConfig.fromJson({
      'id_server': 'id.example',
      'api_server': 'https://account.example',
    });
    expect(MdServerConfig.fromJson({'id_server': 'id.example'}).matches(local),
        isTrue);
    expect(MdServerConfig.fromJson({'id_server': ''}).matches(local), isFalse);
    expect(
        MdServerConfig.fromJson({
          'id_server': 'id.example',
          'api_server': 'https://other.example',
        }).matches(local),
        isFalse);
  });
}
