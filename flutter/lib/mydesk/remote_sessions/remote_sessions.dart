import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show isDesktop, isTest, isWeb;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../devices.dart' show MdDevices;
import '../devices/device_actions.dart' show mdPeerOnline;
import '../wake/wake_model.dart' show mdWakeApiAllowed;

typedef _Account = ({Uri server, String token});

const _selfCloseKey = 'md-self-disconnect';
const _selfCloseWindow = Duration(seconds: 20);

/// The text the host sends when it ends a session on request.
const _closedByPeer = 'Closed manually by the peer';
// Newer controlled sides name a close requested by an account device.
const mdClosedByAccount =
    'Disconnected manually from another device of the account';

/// This device asked the server to end its own sessions to [deviceId]
/// (「断开远控」 on the device page): its session windows close quietly
/// instead of reporting that the peer closed them.
void _markSelfDisconnect(String deviceId) => bind.mainSetLocalOption(
    key: _selfCloseKey,
    value: '$deviceId|${DateTime.now().millisecondsSinceEpoch}');

/// Session windows (separate engines) read the mark through the shared
/// local config. Called from the upstream msgbox handler (custom/apply.py).
bool mdSelfRequestedClose(String peerId, Object? text) {
  // A host whose close reason was lost (older hosts over WebRTC) reads as a
  // plain reset; right after our own request that is the same close.
  if ((text != _closedByPeer &&
          text != mdClosedByAccount &&
          text != 'Reset by the peer') ||
      peerId.isEmpty) {
    return false;
  }
  final mark = bind.mainGetLocalOption(key: _selfCloseKey).split('|');
  if (mark.length != 2 || mark[0] != peerId) return false;
  final at = int.tryParse(mark[1]);
  if (at == null) return false;
  final age = DateTime.now().millisecondsSinceEpoch - at;
  return age >= 0 && age < _selfCloseWindow.inMilliseconds;
}

/// A session window of this controller closed (the host may have vanished:
/// quit, crash, update). Tell the server so 被控中 clears at once instead of
/// waiting for the host's report to lapse; a host still serving the session
/// re-adds it with its next report. Called from FFI.close (custom/apply.py).
void mdReportSessionEnded(String peerId, String? type) {
  final rs = MdRemoteSessions.instance;
  if (!rs._available || peerId.isEmpty) return;
  unawaited(() async {
    try {
      final self = (await bind.mainGetMyId()).trim();
      final account = await rs._account();
      if (self.isEmpty || account == null) return;
      await rs._request(
        'POST',
        ['devices', peerId, 'sessions', 'ended'],
        account,
        body: {'controller_id': self, if (type != null) 'type': type},
      );
    } catch (_) {}
  }());
}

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
  static const _watchTimeout = Duration(seconds: 15);
  static const _watchRetryFloor = Duration(milliseconds: 250);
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
  String? _etag;
  bool _supportsWatch = false;
  Map<String, List<MdRemoteSession>> _sessions = const {};

  String get _token => bind.mainGetLocalOption(key: 'access_token');
  bool get _available => isDesktop && !isWeb && !isTest;

  List<MdRemoteSession> sessionsOf(String deviceId) {
    final token = _cacheAccount?.token;
    if (token == null || token != _token) return const [];
    // An offline host cannot be controlled: its last report is stale until
    // the server lets it expire (a quit or crash that could not withdraw it).
    final peer = MdDevices.instance.byId(deviceId);
    if (peer != null && !mdPeerOnline(peer)) return const [];
    return _sessions[deviceId] ?? const [];
  }

  int countOf(String deviceId) => sessionsOf(deviceId).length;

  void watch() {
    if (!_available || ++_watchers != 1) return;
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
    _etag = null;
    _supportsWatch = false;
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
    String? watchEtag,
  }) async {
    final endpoint = account.server.replace(
      pathSegments: [...account.server.pathSegments, 'api', 'mydesk', ...path],
      queryParameters: watchEtag == null ? null : const {'wait': '1'},
    );
    final request = http.Request(method, endpoint)..followRedirects = false;
    request.headers[HttpHeaders.authorizationHeader] =
        'Bearer ${account.token}';
    if (watchEtag != null) {
      request.headers[HttpHeaders.ifNoneMatchHeader] = watchEtag;
    }
    if (body != null) {
      request.headers[HttpHeaders.contentTypeHeader] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(watchEtag == null ? _timeout : _watchTimeout);
    return account == await _account() ? response : null;
  }

  Future<void> _poll() async {
    if (_watchers == 0 || _polling) return;
    _polling = true;
    var nextPoll = _pollInterval;
    try {
      final start = _generation;
      final account = await _account();
      if (start != _generation || _watchers == 0) return;
      if (_cacheAccount != account) resetAccount();
      if (account == null || _watchers == 0 || account.token != _token) return;
      _cacheAccount = account;
      final generation = _generation;
      final watch = Stopwatch()..start();
      final response = await _request(
        'GET',
        const ['sessions'],
        account,
        watchEtag: _supportsWatch ? _etag : null,
      );
      if (generation != _generation ||
          account.token != _token ||
          _watchers == 0) {
        return;
      }
      if (response?.statusCode == 401) {
        resetAccount();
        return;
      }
      if (response?.statusCode != 200 && response?.statusCode != 304) return;
      final body =
          response!.statusCode == 200 ? utf8.decode(response.bodyBytes) : null;
      if (body != null && body != _lastBody) {
        final index = jsonDecode(body) as Map<String, dynamic>;
        _sessions = {
          for (final entry in index.entries)
            entry.key: List.unmodifiable(
              (entry.value as List).map(
                (item) =>
                    MdRemoteSession.fromJson(item as Map<String, dynamic>),
              ),
            ),
        };
      }
      _etag = response.headers[HttpHeaders.etagHeader];
      _supportsWatch =
          response.headers['x-cc-sessions-watch'] == '1' && _etag != null;
      if (_supportsWatch) {
        nextPoll = watch.elapsed >= _watchRetryFloor
            ? Duration.zero
            : _watchRetryFloor - watch.elapsed;
      }
      if (body == null || body == _lastBody) return;
      _lastBody = body;
      notifyListeners();
    } catch (_) {
      // Keep the last successful snapshot for transient network failures.
    } finally {
      _polling = false;
      if (_watchers > 0) {
        _timer?.cancel();
        _timer = Timer(nextPoll, () => unawaited(_poll()));
      }
    }
  }

  Future<bool> disconnect(String deviceId, {String? sessionId}) async {
    if (!_available || deviceId.isEmpty) return false;
    final selfId = MdDevices.instance.selfId;
    if (selfId.isNotEmpty &&
        sessionsOf(deviceId).any((s) =>
            s.controllerId == selfId &&
            (sessionId == null || s.id == sessionId))) {
      _markSelfDisconnect(deviceId);
    }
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
