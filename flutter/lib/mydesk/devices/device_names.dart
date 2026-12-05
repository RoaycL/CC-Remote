import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show gFFI;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;

import '../wake/wake_model.dart' show mdWakeApiAllowed;

typedef _Session = ({String username, String token});

class MdDeviceNames extends ChangeNotifier {
  MdDeviceNames._();
  static final instance = MdDeviceNames._();

  static final _client = http.Client();
  static const _timeout = Duration(seconds: 8);

  _Session? _cacheSession;
  Uri? _cacheServer;
  Map<String, String> _names = const {};
  Future<void> _pending = Future.value();
  int _generation = 0;

  _Session? get _session {
    final username = gFFI.userModel.userName.value;
    if (username.isEmpty) return null;
    final token = bind.mainGetLocalOption(key: 'access_token');
    return token.isEmpty ? null : (username: username, token: token);
  }

  String? nameOf(String id) {
    final name = _names[id];
    return name != null && _cacheSession == _session ? name : null;
  }

  void resetAccount() {
    _generation++;
    _cacheSession = null;
    _cacheServer = null;
    _pending = Future.value();
    _clearNames();
  }

  void _clearNames() {
    if (_names.isEmpty) return;
    _names = const {};
    notifyListeners();
  }

  Future<void> pull() async {
    await _request();
  }

  Future<bool> push(String id, String name) => _request(id: id, name: name);

  Future<Uri?> _server() async {
    final api = (await bind.mainGetApiServer()).trim();
    final server = Uri.tryParse(api.replaceFirst(RegExp(r'/+$'), ''));
    return server != null && mdWakeApiAllowed(server) ? server : null;
  }

  Future<bool> _request({String? id, String? name}) {
    final session = _session;
    if (_cacheSession != session) {
      resetAccount();
      _cacheSession = session;
    }
    if (session == null) return Future.value(false);

    final generation = _generation;
    bool isCurrent() => generation == _generation && session == _session;

    // A GET started before a PUT must not overwrite the new alias.
    final result = _pending.then((_) async {
      try {
        if (!isCurrent()) return false;
        final server = await _server();
        if (server == null || !isCurrent()) return false;
        if (server != _cacheServer) {
          _cacheServer = server;
          _clearNames();
        }
        final endpoint = server.replace(pathSegments: [
          ...server.pathSegments,
          'api',
          'mydesk',
          'device-names',
          if (id != null) id,
        ]);
        final request = http.Request(id == null ? 'GET' : 'PUT', endpoint)
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer ${session.token}';
        if (id != null) {
          request.headers['Content-Type'] = 'application/json';
          request.body = jsonEncode({'name': name});
        }
        final response = await _client
            .send(request)
            .then(http.Response.fromStream)
            .timeout(_timeout);
        if (!isCurrent() || await _server() != server || !isCurrent()) {
          return false;
        }
        if (response.statusCode != 200) {
          debugPrint(
              'MyDesk device names request returned ${response.statusCode}');
          return false;
        }

        final body =
            jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
        final Map<String, String> next;
        if (id == null) {
          final rows = body['names'] as Map<String, dynamic>;
          next = {
            for (final entry in rows.entries)
              entry.key:
                  (entry.value as Map<String, dynamic>)['name'] as String,
          };
        } else {
          next = {..._names};
          if (body['deleted'] == true) {
            next.remove(id);
          } else {
            next[id] = body['name'] as String;
          }
        }
        if (id != null || !mapEquals(_names, next)) {
          _names = next;
          notifyListeners();
        }
        return true;
      } catch (_) {
        debugPrint('Unable to sync MyDesk device names');
        return false;
      }
    });
    _pending = result.then<void>((_) {});
    return result;
  }
}
