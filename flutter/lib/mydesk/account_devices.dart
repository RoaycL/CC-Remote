import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

Future<Map<String, Peer>> fetchMdAccountDevices({
  required String apiServer,
  required String username,
  required Map<String, String> headers,
}) async {
  final endpoint = Uri.parse('$apiServer/api/peers');
  const pageSize = 100;
  final peers = <String, Peer>{};
  int page = 1;
  int seen = 0;
  while (true) {
    final response = await http.get(
      endpoint.replace(queryParameters: {
        // v2.7 reads page. RustDesk Pro uses current.
        'page': '$page',
        'current': '$page',
        'pageSize': '$pageSize',
        'accessible': '',
        'status': '1',
      }),
      headers: headers,
    );
    if (response.statusCode != 200) {
      throw RequestException(
          response.statusCode, 'Unable to load account devices');
    }
    final body = jsonDecode(decode_http_response(response));
    if (body is! Map || body['total'] is! int || body['data'] is! List) {
      throw const FormatException('Invalid /api/peers response');
    }
    final rows = body['data'] as List;
    seen += rows.length;
    for (final row in rows) {
      // Admins and members of shared groups can also receive other users' peers.
      if (row is! Map<String, dynamic> || row['user_name'] != username) {
        continue;
      }
      final payload = PeerPayload.fromJson(row);
      final peer = PeerPayload.toPeer(payload);
      if (peer.platform.isEmpty) {
        peer.platform =
            payload.info['os']?.toString().split(' / ').first.trim() ?? '';
      }
      if (peer.id.isNotEmpty) peers[peer.id] = peer;
    }
    if (rows.isEmpty || seen >= (body['total'] as int) || page >= 100) {
      return peers;
    }
    page++;
  }
}
