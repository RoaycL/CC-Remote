import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

const relayAddressField = 'relay_server';
const relayKeyField = 'relay_key';

bool isValidRelayKey(String value) =>
    value.length <= 128 && !RegExp(r'[^A-Za-z0-9+/=_-]').hasMatch(value);

class AccountConfigSnapshot {
  const AccountConfigSnapshot(this.fields, this.etag);

  final Map<String, dynamic>? fields;
  final String? etag;
  int? get updatedAt => fields?['updated_at'] as int?;
}

class AccountConfigHttpError implements Exception {
  const AccountConfigHttpError(this.status);
  final int status;
}

class AccountConfigHttp {
  AccountConfigHttp(this.endpoint, this.token, {http.Client? client})
      : _client = client ?? http.Client();

  final Uri endpoint;
  final String token;
  final http.Client _client;

  void close() => _client.close();

  Future<AccountConfigSnapshot> fetch([AccountConfigSnapshot? known]) async {
    final response = await _send('GET', etag: known?.etag);
    if (response.statusCode == 304 && known != null) return known;
    if (response.statusCode == 404) {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is Map && body['error'] == 'not_found') {
        return const AccountConfigSnapshot(null, null);
      }
    }
    return _snapshot(response);
  }

  Future<AccountConfigSnapshot> merge(
    Map<String, String> fields, {
    AccountConfigSnapshot? known,
    required Future<bool> Function() isActive,
  }) async {
    var snapshot = known ?? await fetch();
    for (var attempt = 0; attempt < 3; attempt++) {
      if (!await isActive()) throw const AccountConfigHttpError(401);
      final response =
          await _send('PATCH', fields: fields, etag: snapshot.etag);
      if (response.statusCode != 412) return _snapshot(response);
      if (!await isActive()) throw const AccountConfigHttpError(401);
      snapshot = await fetch();
    }
    throw const AccountConfigHttpError(412);
  }

  Future<http.Response> _send(
    String method, {
    Map<String, String>? fields,
    String? etag,
  }) {
    if (endpoint.scheme != 'https' || endpoint.userInfo.isNotEmpty) {
      throw const AccountConfigHttpError(0);
    }
    final request = http.Request(method, endpoint)..followRedirects = false;
    request.headers.addAll({
      'Accept': 'application/json',
      'Authorization': 'Bearer $token',
      if (etag != null) (method == 'GET' ? 'If-None-Match' : 'If-Match'): etag,
    });
    if (fields != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(fields);
    }
    return _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 20));
  }

  AccountConfigSnapshot _snapshot(http.Response response) {
    if (response.statusCode != 200) {
      throw AccountConfigHttpError(response.statusCode);
    }
    final fields = jsonDecode(utf8.decode(response.bodyBytes));
    if (fields is! Map<String, dynamic> || fields['updated_at'] is! int) {
      throw const FormatException('Invalid account configuration');
    }
    return AccountConfigSnapshot(fields, response.headers['etag']);
  }
}
