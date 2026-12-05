import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show isDesktop, isTest, isWeb;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../wake/wake_model.dart' show mdWakeApiAllowed;

typedef _Account = ({Uri server, String token});

class MdRemoteSession {
  const MdRemoteSession({
    required this.id,
    required this.controllerId,
    required this.controllerName,
    required this.platform,
    required this.type,
    required this.startedAt,
    required this.sameAccount,
  });

  final String id;
  final String controllerId;
  final String controllerName;
  final String platform;
  final String type;
  final DateTime startedAt;
  final bool sameAccount;

  factory MdRemoteSession.fromJson(Map<String, dynamic> json) =>
      MdRemoteSession(
        id: json['id'] as String,
        controllerId: json['controller_id'] as String,
        controllerName: json['controller_name'] as String,
        platform: json['platform'] as String,
        type: json['type'] as String,
        startedAt: DateTime.fromMillisecondsSinceEpoch(
          (json['started_at'] as int) * 1000,
          isUtc: true,
        ),
        sameAccount: json['same_account'] as bool,
      );
}

class MdRemoteSessions extends ChangeNotifier {
  MdRemoteSessions._();
  static final instance = MdRemoteSessions._();

  static const _pollInterval = Duration(seconds: 5);
  static const _timeout = Duration(seconds: 8);
  // One keep-alive client: a fresh TLS handshake per poll costs ~1 s on
  // cross-border paths and made polls time out.
  static final _client =
      IOClient(HttpClient()..idleTimeout = const Duration(seconds: 30));

  Timer? _timer;
  int _watchers = 0;
  int _generation = 0;
  bool _polling = false;
  _Account? _cacheAccount;
  String? _lastBody;
  Map<String, List<MdRemoteSession>> _sessions = const {};

  String get _token => bind.mainGetLocalOption(key: 'access_token');
  bool get _available => isDesktop && !isWeb && !isTest;

  List<MdRemoteSession> sessionsOf(String deviceId) {
    final token = _cacheAccount?.token;
    if (token == null || token != _token) return const [];
    return _sessions[deviceId] ?? const [];
  }

  int countOf(String deviceId) => sessionsOf(deviceId).length;

  void watch() {
    if (!_available || ++_watchers != 1) return;
    _timer = Timer.periodic(_pollInterval, (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  void unwatch() {
    if (_watchers == 0 || --_watchers != 0) return;
    _timer?.cancel();
    _timer = null;
    resetAccount();
  }

  void resetAccount() {
    _generation++;
    _cacheAccount = null;
    _lastBody = null;
    if (_sessions.isEmpty) return;
    _sessions = const {};
    notifyListeners();
  }

  Future<_Account?> _account() async {
    final token = _token;
    if (token.isEmpty) return null;
    final api = (await bind.mainGetApiServer()).trim();
    final server = Uri.tryParse(api.replaceFirst(RegExp(r'/+$'), ''));
    if (server == null || !mdWakeApiAllowed(server) || token != _token) {
      return null;
    }
    return (server: server, token: token);
  }

  Future<http.Response?> _request(
    String method,
    List<String> path,
    _Account account, {
    Map<String, Object>? body,
  }) async {
    final endpoint = account.server.replace(
      pathSegments: [...account.server.pathSegments, 'api', 'mydesk', ...path],
    );
    final request = http.Request(method, endpoint)..followRedirects = false;
    request.headers[HttpHeaders.authorizationHeader] =
        'Bearer ${account.token}';
    if (body != null) {
      request.headers[HttpHeaders.contentTypeHeader] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(_timeout);
    return account == await _account() ? response : null;
  }

  Future<void> _poll() async {
    if (_watchers == 0 || _polling) return;
    _polling = true;
    try {
      final start = _generation;
      final account = await _account();
      if (start != _generation || _watchers == 0) return;
      if (_cacheAccount != account) resetAccount();
      if (account == null || _watchers == 0 || account.token != _token) return;
      _cacheAccount = account;
      final generation = _generation;
      final response = await _request('GET', const ['sessions'], account);
      if (generation != _generation ||
          account.token != _token ||
          _watchers == 0) {
        return;
      }
      if (response?.statusCode == 401) {
        resetAccount();
        return;
      }
      if (response?.statusCode != 200) return;
      final body = utf8.decode(response!.bodyBytes);
      if (body == _lastBody) return;
      final index = jsonDecode(body) as Map<String, dynamic>;
      _sessions = {
        for (final entry in index.entries)
          entry.key: List.unmodifiable(
            (entry.value as List).map(
              (item) => MdRemoteSession.fromJson(item as Map<String, dynamic>),
            ),
          ),
      };
      _lastBody = body;
      notifyListeners();
    } catch (_) {
      // Keep the last successful snapshot for transient network failures.
    } finally {
      _polling = false;
    }
  }

  Future<bool> disconnect(String deviceId, {String? sessionId}) async {
    if (!_available || deviceId.isEmpty) return false;
    try {
      final account = await _account();
      if (account == null) return false;
      final response = await _request(
        'POST',
        ['devices', deviceId, 'disconnect'],
        account,
        body: sessionId == null
            ? {'all': true}
            : {
                'session_ids': [sessionId],
              },
      );
      return response?.statusCode == 202;
    } catch (_) {
      return false;
    }
  }
}
