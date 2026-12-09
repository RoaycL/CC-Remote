import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show gFFI;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;

import '../wake/wake_model.dart' show mdWakeApiAllowed;

typedef _Session = ({String username, String token});

/// The account's synced names, kept in a local option: remote session
/// windows (other isolates) read it, and after a restart or a reopen the
/// last names show at once, before the cloud answers (then the cloud's
/// names replace them). Scoped to the signed-in account, not to its token,
/// so signing in again keeps them; signed out shows none.
const _syncedNamesKey = 'mydesk-synced-device-names';
String _scopeOf(String username) => sha256
    .convert(utf8.encode('mydesk-device-names:$username'))
    .toString()
    .substring(0, 16);
String _localUsername() {
  try {
    final info = bind.mainGetLocalOption(key: 'user_info');
    if (info.isEmpty) return '';
    final name = (jsonDecode(info) as Map<String, dynamic>)['name'];
    return name is String ? name : '';
  } catch (_) {
    return '';
  }
}

String? _syncedRaw;
String? _syncedScope;
Map<String, String> _syncedNames = const {};

/// The stored names of the signed-in account (empty when signed out).
Map<String, String> _storedNames() {
  try {
    if (bind.mainGetLocalOption(key: 'access_token').isEmpty) return const {};
    final username = _localUsername();
    if (username.isEmpty) return const {};
    final scope = _scopeOf(username);
    final raw = bind.mainGetLocalOption(key: _syncedNamesKey);
    if (raw != _syncedRaw || scope != _syncedScope) {
      _syncedRaw = raw;
      _syncedScope = scope;
      _syncedNames = const {};
      if (raw.isNotEmpty) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        if (data['scope'] == scope) {
          _syncedNames = {
            for (final e in (data['names'] as Map<String, dynamic>).entries)
              if (e.value is String && (e.value as String).trim().isNotEmpty)
                e.key: (e.value as String).trim(),
          };
        }
      }
    }
    return _syncedNames;
  } catch (_) {
    return const {};
  }
}

/// The account-wide name of [id], if this account renamed it.
String? mdSyncedDeviceName(String id) => _storedNames()[id];

void _storeSyncedNames(String username, Map<String, String> names) {
  if (username.isEmpty) return;
  unawaited(bind.mainSetLocalOption(
      key: _syncedNamesKey,
      value: jsonEncode({'scope': _scopeOf(username), 'names': names})));
}

class MdDeviceNames extends ChangeNotifier {
  MdDeviceNames._();
  static final instance = MdDeviceNames._();

  static final _client = http.Client();
  static const _timeout = Duration(seconds: 8);

  _Session? _cacheSession;
  Uri? _cacheServer;
  Map<String, String> _names = const {};
  /// Whether [_names] holds the cloud's answer for [_cacheSession].
  bool _loaded = false;
  Future<void> _pending = Future.value();
  int _generation = 0;

  _Session? get _session {
    final username = gFFI.userModel.userName.value;
    if (username.isEmpty) return null;
    final token = bind.mainGetLocalOption(key: 'access_token');
    return token.isEmpty ? null : (username: username, token: token);
  }

  /// The cloud's name once it answered; until then the stored one, so a
  /// renamed device never shows its old name first.
  String? nameOf(String id) {
    final session = _session;
    if (session == null) return null;
    if (_loaded && _cacheSession == session) return _names[id];
    return mdSyncedDeviceName(id);
  }

  void resetAccount() {
    _generation++;
    _cacheSession = null;
    _cacheServer = null;
    _pending = Future.value();
    _clearNames();
  }

  /// Forgets the in-memory answer only: the stored names stay (scoped to
  /// the account) and show until the cloud answers again.
  void _clearNames() {
    if (!_loaded && _names.isEmpty) return;
    _loaded = false;
    _names = const {};
    notifyListeners();
  }

  Future<bool> pull() => _request();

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
          next = {...(_loaded ? _names : _storedNames())};
          if (body['deleted'] == true) {
            next.remove(id);
          } else {
            next[id] = body['name'] as String;
          }
        }
        final changed = !_loaded || !mapEquals(_names, next);
        _names = next;
        _loaded = true;
        if (id != null || !mapEquals(_storedNames(), next)) {
          _storeSyncedNames(session.username, next);
        }
        if (id != null || changed) notifyListeners();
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
