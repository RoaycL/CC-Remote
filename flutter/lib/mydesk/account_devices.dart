import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

/// Hardware details each device reports to the account server
/// (/api/peers info: cpu, memory, os, version), keyed by device ID.
class MdDeviceSpecs {
  final String? cpu;
  final String? memory;
  final String? osVersion;
  final String? version;
  const MdDeviceSpecs({this.cpu, this.memory, this.osVersion, this.version});

  static String? _clean(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  factory MdDeviceSpecs.fromInfo(Map<String, dynamic> info) {
    // "13th Gen Intel(R) Core(TM) i7-13790F, 2.1GHz, 24/16 cores" → model name.
    final cpu = _clean(info['cpu']?.toString().split(', ').first);
    // "31.77GB" → "31.77 GB".
    final memory = _clean(info['memory'])?.replaceFirstMapped(
        RegExp(r'^([\d.]+)\s*([KMGT]B)$'), (m) => '${m[1]} ${m[2]}');
    // "windows / Windows 11 Pro - 11 (26300)" → "Windows 11 Pro (26300)".
    final os = info['os']?.toString() ?? '';
    final osVersion = _clean(
        (os.contains(' / ') ? os.substring(os.indexOf(' / ') + 3) : '')
            .replaceFirstMapped(
                RegExp(r' - [\d.]+ (\(\d+\))\s*$'), (m) => ' ${m[1]}')
            .replaceFirst(RegExp(r'^MacOS\b'), 'macOS'));
    return MdDeviceSpecs(
      cpu: cpu,
      memory: memory,
      osVersion: osVersion,
      version: _clean(info['version']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MdDeviceSpecs &&
      other.cpu == cpu &&
      other.memory == memory &&
      other.osVersion == osVersion &&
      other.version == version;

  @override
  int get hashCode => Object.hash(cpu, memory, osVersion, version);
}

/// Specs from the last successful [fetchMdAccountDevices].
Map<String, MdDeviceSpecs> mdAccountDeviceSpecs = const {};

Future<Map<String, Peer>> fetchMdAccountDevices({
  required String apiServer,
  required String username,
  required Map<String, String> headers,
}) async {
  final endpoint = Uri.parse('$apiServer/api/peers');
  const pageSize = 100;
  final peers = <String, Peer>{};
  final specs = <String, MdDeviceSpecs>{};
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
      if (peer.id.isNotEmpty) {
        peers[peer.id] = peer;
        specs[peer.id] = MdDeviceSpecs.fromInfo(payload.info);
      }
    }
    if (rows.isEmpty || seen >= (body['total'] as int) || page >= 100) {
      mdAccountDeviceSpecs = Map.unmodifiable(specs);
      return peers;
    }
    page++;
  }
}
