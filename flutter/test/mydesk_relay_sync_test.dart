import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/mydesk/relay/relay_sync.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final endpoint =
      Uri.parse('https://api.example.invalid/api/mydesk/server-config');

  test('conditional polling reuses the unchanged account revision', () async {
    var calls = 0;
    final api = AccountConfigHttp(endpoint, 'example-token',
        client: MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.followRedirects, isFalse);
      calls++;
      if (calls == 1) {
        return http.Response(
            '{"relay_server":"relay.example.invalid","updated_at":4}', 200,
            headers: {'etag': '"4"'});
      }
      expect(request.headers['if-none-match'], '"4"');
      return http.Response('', 304);
    }));
    addTearDown(api.close);

    final snapshot = await api.fetch();
    expect(snapshot.updatedAt, 4);
    expect(await api.fetch(snapshot), same(snapshot));
  });

  test('412 refetches and retries only the explicitly cleared fields',
      () async {
    var attempts = 0;
    final api = AccountConfigHttp(endpoint, 'example-token',
        client: MockClient((request) async {
      final fields = {
        'id_server': 'id.example.invalid',
        'relay_server': 'relay.example.invalid',
        'relay_key': 'example-key',
      };
      if (request.method == 'GET') {
        return http.Response(jsonEncode({...fields, 'updated_at': 2}), 200,
            headers: {'etag': '"2"'});
      }
      expect(request.method, 'PATCH');
      expect(jsonDecode(request.body), {'relay_key': ''});
      attempts++;
      if (attempts == 1) {
        expect(request.headers['if-match'], '"1"');
        return http.Response('{"error":"precondition_failed"}', 412);
      }
      expect(request.headers['if-match'], '"2"');
      return http.Response(
          jsonEncode({...fields, 'relay_key': '', 'updated_at': 3}), 200,
          headers: {'etag': '"3"'});
    }));
    addTearDown(api.close);

    final updated = await api.merge({'relay_key': ''},
        known: const AccountConfigSnapshot({'updated_at': 1}, '"1"'),
        isActive: () async => true);
    expect(attempts, 2);
    expect(updated.updatedAt, 3);
    expect(updated.fields?['id_server'], 'id.example.invalid');
    expect(updated.fields?['relay_server'], 'relay.example.invalid');
    expect(updated.fields?['relay_key'], '');
  });

  test('HTTP and redirects cannot transfer relay credentials', () async {
    final cleartext = AccountConfigHttp(
        endpoint.replace(scheme: 'http'), 'token',
        client: MockClient((_) async => throw StateError('unexpected HTTP')));
    addTearDown(cleartext.close);
    await expectLater(
        cleartext.fetch(), throwsA(isA<AccountConfigHttpError>()));

    final redirect = AccountConfigHttp(endpoint, 'token',
        client: MockClient((request) async {
      expect(request.url, endpoint);
      expect(request.followRedirects, isFalse);
      return http.Response('', 307,
          headers: {'location': 'http://elsewhere.invalid'});
    }));
    addTearDown(redirect.close);
    await expectLater(
        redirect.merge({'relay_key': 'example-key'},
            known: const AccountConfigSnapshot(null, null),
            isActive: () async => true),
        throwsA(isA<AccountConfigHttpError>()
            .having((e) => e.status, 'status', 307)));
  });
}
