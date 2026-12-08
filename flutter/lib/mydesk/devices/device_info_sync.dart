// 设备信息's extra hardware rows (显卡 / 网卡 / 主板 / 型号): each device
// publishes its own details to /api/mydesk/device-info and reads everyone
// else's, so every device of the account shows the same details.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;

import '../wake/wake_model.dart' show mdWakeApiAllowed;

class MdDeviceInfo extends ChangeNotifier {
  MdDeviceInfo._();
  static final instance = MdDeviceInfo._();

  static final _client = http.Client();
  static const _timeout = Duration(seconds: 8);
  static const _pullEvery = Duration(minutes: 5);

  Map<String, Map<String, String>> _devices = const {};
  String _scope = '';
  String? _published;
  DateTime? _pulledAt;
  bool _busy = false;

  /// Published hardware details of [id] (keys gpu, nic, board, model).
  Map<String, String> of(String id) => _devices[id] ?? const {};

  /// Publishes this device's details once per account and refreshes the
  /// account's details at most every few minutes (events force a pull).
  Future<void> sync(String selfId, {bool force = false}) async {
    if (_busy) return;
    _busy = true;
    try {
      final session = await _session();
      if (session == null) {
        _reset('');
        return;
      }
      final (server, token) = session;
      final scope = '$server|$token';
      if (scope != _scope) _reset(scope);
      if (selfId.isNotEmpty) {
        final specs = await bind.mainGetCommon(key: 'md-device-specs');
        final key = '$selfId|$specs';
        if (specs.startsWith('{') && _published != key) {
          final ok = await _send('PUT', server, token, selfId, specs);
          if (ok != null && scope == _scope) _published = key;
        }
      }
      final pulledAt = _pulledAt;
      if (force ||
          pulledAt == null ||
          DateTime.now().difference(pulledAt) > _pullEvery) {
        final body = await _send('GET', server, token, null, null);
        if (body == null || scope != _scope) return;
        _pulledAt = DateTime.now();
        final rows = body['devices'];
        if (rows is! Map) return;
        final next = <String, Map<String, String>>{
          for (final entry in rows.entries)
            if (entry.value is Map)
              entry.key as String: {
                for (final field in (entry.value as Map).entries)
                  if (field.value is String &&
                      (field.value as String).isNotEmpty)
                    field.key as String: field.value as String,
              },
        };
        if (!mapEquals(next.map((k, v) => MapEntry(k, v.toString())),
            _devices.map((k, v) => MapEntry(k, v.toString())))) {
          _devices = next;
          notifyListeners();
        }
      }
    } catch (_) {
      debugPrint('Unable to sync MyDesk device info');
    } finally {
      _busy = false;
    }
  }

  void _reset(String scope) {
    _scope = scope;
    _published = null;
    _pulledAt = null;
    if (_devices.isNotEmpty) {
      _devices = const {};
      notifyListeners();
    }
  }

  Future<(Uri, String)?> _session() async {
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty) return null;
    final api = (await bind.mainGetApiServer()).trim();
    final server = Uri.tryParse(api.replaceFirst(RegExp(r'/+$'), ''));
    if (server == null || !mdWakeApiAllowed(server)) return null;
    return (server, token);
  }

  Future<Map<String, dynamic>?> _send(
      String method, Uri server, String token, String? id, String? body) async {
    final endpoint = server.replace(pathSegments: [
      ...server.pathSegments,
      'api',
      'mydesk',
      'device-info',
      if (id != null) id,
    ]);
    final request = http.Request(method, endpoint)
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = body;
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(_timeout);
    if (response.statusCode != 200) {
      debugPrint('MyDesk device info $method returned ${response.statusCode}');
      return null;
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    return decoded is Map<String, dynamic> ? decoded : null;
  }
}
