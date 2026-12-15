import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../devices.dart';

enum MdWakeState { idle, sending, sent, waitingOnline, online, failed }

enum MdWakeFailure {
  noAgent,
  noNetworkInfo,
  agentOffline,
  timeout,
  network,
  notLoggedIn,
}

const _prefix = '/api/mydesk';
const _agentPath = '$_prefix/wake-agent';
const _wakePath = '$_prefix/wake';
const _networkIndex = '$_prefix/devices/network';
const _presenceInterval = Duration(seconds: 10);

const _accountOption = 'mydesk-wake-account';
const _requestTimeout = Duration(seconds: 35);
const _agentErrors = {
  'sync_unavailable',
  'poll_unavailable',
  'preference_write_failed',
  'udp_send_failed',
  'local_network_denied',
  'unauthorized',
};

String _token() => bind.mainGetLocalOption(key: 'access_token');

String _fingerprint(String server, String value) =>
    sha256.convert(utf8.encode('$server\n$value')).toString();

String _server(String value) => value.trim().replaceFirst(RegExp(r'/+$'), '');

@visibleForTesting
bool mdWakeApiAllowed(Uri uri) {
  final host = uri.host;
  return host.isNotEmpty &&
      host != 'admin.rustdesk.com' &&
      uri.userInfo.isEmpty &&
      !uri.authority.contains('@') &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      (uri.scheme == 'https' ||
          (uri.scheme == 'http' &&
              (host == 'localhost' ||
                  InternetAddress.tryParse(host)?.isLoopback == true)));
}

@visibleForTesting
MdWakeState mdWakeAgentResult(List<Map<String, dynamic>> results) {
  if (results.any((result) => result['sent'] == true)) {
    return MdWakeState.waitingOnline;
  }
  if (results.isNotEmpty &&
      results.every((result) => result['sent'] == false)) {
    return MdWakeState.failed;
  }
  return MdWakeState.sending;
}

class _WakeHttpError implements Exception {
  const _WakeHttpError(this.status);
  final int status;
}

class _WakeSession {
  _WakeSession(this.user, this.token, this.server, this.deviceId);

  final String user;
  final String token;
  final String server;
  final String deviceId;
  HttpClient? _client;
  HttpClient? _metadataClient;

  HttpClient _connect() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..findProxy = (uri) => uri.scheme == 'http'
        ? 'DIRECT'
        : HttpClient.findProxyFromEnvironment(uri);

  String get accountBinding => _fingerprint(server, token);

  String get preference => 'mydesk-wake-agent-${_fingerprint(server, user)}';

  bool get current =>
      user == gFFI.userModel.userName.value && token == _token();

  bool get authenticated {
    try {
      final binding =
          jsonDecode(bind.mainGetLocalOption(key: _accountOption)) as List;
      return binding.length == 2 &&
          binding[0] == accountBinding &&
          binding[1] == user;
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
  }

  bool matches(_WakeSession other) =>
      user == other.user &&
      token == other.token &&
      server == other.server &&
      deviceId == other.deviceId;

  static Future<_WakeSession?> load() async {
    final user = gFFI.userModel.userName.value;
    final token = _token();
    if (user.isEmpty || token.isEmpty) return null;
    final server = _server(await bind.mainGetApiServer());
    final uri = Uri.tryParse(server);
    if (uri == null || !mdWakeApiAllowed(uri)) {
      throw const FormatException('MyDesk API server unavailable');
    }
    final deviceId = await bind.mainGetMyId();
    final session = _WakeSession(user, token, server, deviceId);
    return session.current ? session : null;
  }

  void close() {
    _client?.close(force: true);
    _client = null;
    _metadataClient?.close(force: true);
    _metadataClient = null;
  }

  Future<Map<String, dynamic>> request(
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    bool put = false,
    bool unregister = false,
    Duration timeout = _requestTimeout,
  }) async {
    if (!unregister && !current) throw const _WakeHttpError(401);
    final uri = Uri.parse('$server$path').replace(queryParameters: query);
    final metadata = path == _networkIndex || path.endsWith('/network');
    final client =
        metadata ? (_metadataClient ??= _connect()) : (_client ??= _connect());
    HttpClientRequest? request;
    var timedOut = false;
    Future<Map<String, dynamic>> exchange() async {
      final outgoing = await client.openUrl(
        body == null
            ? 'GET'
            : put
                ? 'PUT'
                : 'POST',
        uri,
      );
      request = outgoing;
      if (timedOut || (!unregister && !current)) {
        outgoing.abort();
        throw const _WakeHttpError(401);
      }
      outgoing.followRedirects = false;
      outgoing.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        outgoing.headers.contentType = ContentType.json;
        outgoing.add(utf8.encode(jsonEncode(body)));
      }
      final response = await outgoing.close();
      if (response.statusCode != 200) {
        if (response.statusCode == 401) {
          client.close(force: true);
        } else {
          await response.drain<void>();
        }
        throw _WakeHttpError(response.statusCode);
      }
      if (unregister) {
        await response.drain<void>();
        return {};
      }
      final data = await utf8.decoder.bind(response).join();
      if (!current) throw const _WakeHttpError(401);
      return jsonDecode(data) as Map<String, dynamic>;
    }

    return exchange().timeout(
      timeout,
      onTimeout: () {
        timedOut = true;
        request?.abort();
        // A response body may still be open after the request has completed.
        client.close(force: true);
        if (identical(client, _client)) _client = null;
        if (identical(client, _metadataClient)) _metadataClient = null;
        throw TimeoutException('MyDesk wake request timed out');
      },
    );
  }
}

class MdWakeAgent extends ChangeNotifier {
  static final instance = MdWakeAgent._();
  MdWakeAgent._();

  bool _started = false;
  bool _enabled = false;
  bool _syncing = false;
  bool _syncPending = false;
  bool _loggingOut = false;
  bool _polling = false;
  bool _hostedInBackground = false;
  bool _backgroundRunning = false;
  _WakeSession? _session;
  bool? _declaredEnabled;
  String? _unauthorizedToken;
  DateTime? _retryAt;
  Duration _backoff = const Duration(seconds: 3);
  final _handledJobs = <String, DateTime>{};
  bool _activity = false;
  String? _reportedInterfaces;
  DateTime? _reportAt;
  DateTime? _indexAt;
  DateTime? _lastWakeAt;
  String? _lastError;
  Future<void> _preferenceWrite = Future<void>.value();

  bool get enabled => _enabled;
  bool get hostedInBackground => _hostedInBackground;
  bool get running =>
      (_hostedInBackground ? _backgroundRunning : _polling) &&
      _enabled &&
      !_loggingOut &&
      _session?.current == true &&
      _unauthorizedToken != _session?.token;
  DateTime? get lastWakeAt => _lastWakeAt;
  String? get lastError => _lastError;

  void start() {
    if (_started || !isDesktop || isWeb || isTest) return;
    _started = true;
    MdWake.instance._startTracking();
    gFFI.userModel.userName.listen((_) {
      if (_session?.current == false) _session?.close();
      MdWake.instance._clearSession();
      notifyListeners();
      unawaited(_sync());
    });
    Timer.periodic(_presenceInterval, (_) => unawaited(_sync()));
    unawaited(_sync());
    notifyListeners();
  }

  Future<void> rememberLogin(String? api, String token, String user) async {
    if (!isDesktop || isWeb || isTest || _loggingOut) return;
    try {
      await rememberAccount(api ?? await bind.mainGetApiServer(), token, user);
    } catch (_) {
      _setError('preference_write_failed');
    }
  }

  // Only successful login and current-user responses can populate this binding.
  Future<void> rememberAccount(String api, String token, String user) async {
    if (!isDesktop ||
        isWeb ||
        isTest ||
        user.isEmpty ||
        token.isEmpty ||
        _loggingOut) {
      return;
    }
    final server = _server(api);
    if (!mdWakeApiAllowed(Uri.tryParse(server) ?? Uri())) return;
    try {
      await bind.mainSetLocalOption(
        key: _accountOption,
        value: jsonEncode([_fingerprint(server, token), user]),
      );
      if (_started) unawaited(_sync());
    } catch (_) {
      _setError('preference_write_failed');
    }
  }

  Future<void> beforeLogout() async {
    if (!isDesktop || isWeb || isTest) return;
    _loggingOut = true;
    final old = _session;
    old?.close();
    try {
      final session = old ?? await _WakeSession.load();
      try {
        await bind.mainSetLocalOption(key: _accountOption, value: '');
        if (session != null &&
            _unauthorizedToken != session.token &&
            (_enabled ||
                bind.mainGetLocalOption(key: session.preference) == 'Y')) {
          await _unregister(session);
        }
      } finally {
        session?.close();
      }
    } catch (_) {
      _setError('sync_unavailable');
    }
  }

  void afterLogout() {
    _loggingOut = false;
    if (_started) unawaited(_sync());
  }

  Future<void> _unregister(_WakeSession old) async {
    final cleanup = _WakeSession(old.user, old.token, old.server, old.deviceId);
    try {
      await cleanup.request(
        _agentPath,
        put: true,
        unregister: true,
        timeout: const Duration(seconds: 3),
        body: {'device_id': cleanup.deviceId, 'enabled': false},
      );
    } on _WakeHttpError catch (error) {
      if (error.status != 401 && error.status != 404) rethrow;
    } finally {
      cleanup.close();
    }
  }

  Future<void> setEnabled(bool value) async {
    start();
    final session = _session;
    if (!_started || session == null || !session.current || _enabled == value) {
      return;
    }
    _enabled = value;
    _lastError = null;
    if (!value) session.close();
    notifyListeners();
    _preferenceWrite = _preferenceWrite.then((_) async {
      try {
        await bind.mainSetLocalOption(
          key: session.preference,
          value: value ? 'Y' : '',
        );
        if ((bind.mainGetLocalOption(key: session.preference) == 'Y') !=
            value) {
          _setError('preference_write_failed');
        }
      } catch (_) {
        _setError('preference_write_failed');
      }
    });
    await _preferenceWrite;
    unawaited(_sync());
  }

  void _setError(String? error) {
    if (_lastError == error) return;
    _lastError = error;
    notifyListeners();
  }

  bool _active(_WakeSession session) =>
      !_hostedInBackground &&
      !_loggingOut &&
      _enabled &&
      identical(_session, session) &&
      session.current;

  void _changeSession(_WakeSession? session) {
    final hadSession = _session != null;
    _session?.close();
    _session = session;
    _enabled = session != null &&
        bind.mainGetLocalOption(key: session.preference) == 'Y';
    _retryAt = null;
    _backoff = const Duration(seconds: 3);
    if (session != null && _unauthorizedToken != session.token) {
      _unauthorizedToken = null;
    }
    _declaredEnabled = null;
    _backgroundRunning = false;
    _reportedInterfaces = null;
    _reportAt = null;
    _indexAt = null;
    _lastWakeAt = null;
    _lastError = null;
    if (hadSession) MdWake.instance._clearSession();
    notifyListeners();
  }

  Future<void> _sync() async {
    if (_syncing) {
      _syncPending = true;
      return;
    }
    _syncing = true;
    try {
      var loaded = _loggingOut ? null : await _WakeSession.load();
      if (loaded?.authenticated != true) loaded = null;
      if (_loggingOut) loaded = null;
      final previous = _session;
      if (loaded == null
          ? previous != null
          : previous?.matches(loaded) != true) {
        final unregister = !_loggingOut &&
            !_hostedInBackground &&
            _declaredEnabled == true &&
            previous?.token != _unauthorizedToken;
        _changeSession(loaded);
        if (unregister && previous != null) await _unregister(previous);
      }
      await _refreshBackground();
      await _setActivity(!_hostedInBackground && !_loggingOut && _enabled);
      final session = _session;
      if (session == null || !session.current || _loggingOut) return;
      if (_unauthorizedToken == session.token) {
        _setError('unauthorized');
        return;
      }
      if (_retryAt?.isAfter(DateTime.now()) == true) return;
      if (_hostedInBackground) {
        await _refreshIndex(session);
      } else {
        await _syncAgent(session);
        if (_declaredEnabled != null) await _syncNetwork(session);
      }
    } catch (error) {
      final session = _session;
      if (session != null && session.current && !_loggingOut) {
        _requestFailed(session, error, 'sync_unavailable');
      } else if (_enabled && !_loggingOut) {
        _changeSession(null);
        _setError('sync_unavailable');
      }
    } finally {
      _syncing = false;
      if (_syncPending) {
        _syncPending = false;
        unawaited(_sync());
      }
    }
  }

  Future<void> _setActivity(bool enabled) async {
    if (_activity == enabled || !Platform.isMacOS) return;
    await bind.mainGetCommon(key: 'md-wake:activity:$enabled');
    _activity = enabled;
  }

  void _requestFailed(_WakeSession session, Object error, String code) {
    if (error is _WakeHttpError && error.status == 401) {
      _unauthorizedToken = session.token;
      session.close();
      _setError('unauthorized');
      return;
    }
    if (_unauthorizedToken == session.token) return;
    _retryAt = DateTime.now().add(_backoff);
    _backoff = Duration(seconds: (_backoff.inSeconds * 2).clamp(3, 300));
    if (_lastError != 'local_network_denied') _setError(code);
  }

  Future<void> _refreshBackground() async {
    final raw = await bind.mainGetCommon(key: 'md-wake:background');
    final hosted = raw.isNotEmpty;
    final data = hosted ? jsonDecode(raw) as Map<String, dynamic> : null;
    final session = _session;
    final status =
        session != null && data?['account_binding'] == session.accountBinding
            ? data
            : null;
    final running = status?['running'] == true;
    final lastWake = status?['last_wake_ms'] as int?;
    final timestamp =
        lastWake == null ? null : DateTime.fromMillisecondsSinceEpoch(lastWake);
    final rawError = status?['error'];
    final error = _agentErrors.contains(rawError) ? rawError as String : null;
    if (error == 'unauthorized' && session != null) {
      _unauthorizedToken = session.token;
      session.close();
    }
    if (_hostedInBackground != hosted) {
      _hostedInBackground = hosted;
      if (hosted && _polling) _session?.close();
      _declaredEnabled = null;
      _reportedInterfaces = null;
      _reportAt = null;
      _lastWakeAt = timestamp;
      _lastError = error;
      _backgroundRunning = running;
      notifyListeners();
    } else if (hosted &&
        (_backgroundRunning != running ||
            _lastWakeAt != timestamp ||
            _lastError != error)) {
      _backgroundRunning = running;
      _lastWakeAt = timestamp;
      _lastError = error;
      notifyListeners();
    }
  }

  Future<void> _syncAgent(_WakeSession session) async {
    if (session.deviceId.isEmpty || _polling || _loggingOut) return;
    if (await bind.mainGetCommon(key: 'md-wake:acquire') != 'true') return;
    var polling = false;
    try {
      if (!session.current || _loggingOut) return;
      if (_declaredEnabled != _enabled) {
        final desired = _enabled;
        await session.request(
          _agentPath,
          put: true,
          body: {'device_id': session.deviceId, 'enabled': desired},
        );
        _declaredEnabled = desired;
      }
      if (_active(session) && _declaredEnabled == true) {
        polling = true;
        unawaited(_poll(session));
      }
    } finally {
      if (!polling) await bind.mainGetCommon(key: 'md-wake:release');
    }
  }

  Future<void> _syncNetwork(_WakeSession session) async {
    await _reportNetwork(session);
    if (_unauthorizedToken != session.token) await _refreshIndex(session);
  }

  Future<void> _reportNetwork(_WakeSession session) async {
    if (session.deviceId.isEmpty) return;
    final snapshot = await bind.mainGetCommon(key: 'md-wake:interfaces');
    final interfaces = jsonDecode(snapshot) as List<dynamic>;
    if (interfaces.isEmpty || _loggingOut) return;
    final now = DateTime.now();
    final last = _reportAt;
    if (snapshot == _reportedInterfaces &&
        last != null &&
        now.difference(last) < const Duration(minutes: 30)) {
      return;
    }
    final id = Uri.encodeComponent(session.deviceId);
    final hostname = Platform.localHostname.replaceFirst(
      RegExp(r'\.local$'),
      '',
    );
    await session.request(
      '$_prefix/devices/$id/network',
      put: true,
      body: {
        'device_id': session.deviceId,
        'name': String.fromCharCodes(hostname.runes.take(150)),
        'interfaces': interfaces,
      },
    );
    _reportedInterfaces = snapshot;
    _reportAt = now;
    _indexAt = null;
  }

  Future<void> _refreshIndex(_WakeSession session) async {
    if (_loggingOut) return;
    final now = DateTime.now();
    final last = _indexAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    final response = await session.request(_networkIndex);
    MdWake.instance._setKnownDevices(
      (response['device_ids'] as List<dynamic>).cast<String>().toSet(),
    );
    _indexAt = now;
  }

  Future<void> _poll(_WakeSession session) async {
    _polling = true;
    notifyListeners();
    try {
      while (_active(session) && _unauthorizedToken != session.token) {
        final elapsed = Stopwatch()..start();
        final Map<String, dynamic> response;
        try {
          response = await session.request(
            '$_agentPath/poll',
            query: {'device_id': session.deviceId},
          );
        } on _WakeHttpError catch (error) {
          if (error.status == 404 && _active(session)) _declaredEnabled = null;
          rethrow;
        }
        if (!_active(session)) break;
        final received = Stopwatch()..start();
        var dropped = false;
        for (final job in (response['jobs'] as List<dynamic>)
            .cast<Map<String, dynamic>>()) {
          if (!_active(session)) break;
          final ttl = Duration(milliseconds: job['ttl_ms'] as int);
          final id = job['job_id'] as String;
          if (!_rememberJob(id) || received.elapsed >= ttl) {
            dropped = true;
            continue;
          }
          if (!await _send(session, job, () => received.elapsed < ttl)) {
            dropped = true;
          }
        }
        if (dropped) throw StateError('Expired or duplicate wake job');
        _retryAt = null;
        _backoff = const Duration(seconds: 3);
        if (_lastError == 'poll_unavailable' ||
            _lastError == 'sync_unavailable') {
          _setError(null);
        }
        final remaining = const Duration(seconds: 1) - elapsed.elapsed;
        if (remaining > Duration.zero) await Future<void>.delayed(remaining);
      }
    } catch (error) {
      if (_active(session)) {
        _requestFailed(session, error, 'poll_unavailable');
      }
    } finally {
      try {
        await bind.mainGetCommon(key: 'md-wake:release');
      } catch (_) {
        _setError('sync_unavailable');
      }
      _polling = false;
      notifyListeners();
      if (!_enabled || !session.current) unawaited(_sync());
    }
  }

  bool _rememberJob(String id) {
    final now = DateTime.now();
    _handledJobs.removeWhere((_, until) => !until.isAfter(now));
    if (_handledJobs.containsKey(id)) return false;
    if (_handledJobs.length >= 512) {
      _handledJobs.remove(_handledJobs.keys.first);
    }
    _handledJobs[id] = now.add(const Duration(seconds: 150));
    return true;
  }

  Future<bool> _send(
    _WakeSession session,
    Map<String, dynamic> job,
    bool Function() unexpired,
  ) async {
    var sent = false;
    var denied = false;
    final payload = jsonEncode(job['packets']);
    for (var round = 0; round < 3; round++) {
      if (round > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      if (!_active(session) || !unexpired()) break;
      try {
        final result = await bind.mainGetCommon(key: 'md-wake:send:$payload');
        sent = sent || result == 'udp_sent';
        denied = denied || result == 'local_network_denied';
      } catch (_) {
        // Other rounds can still send successfully.
      }
    }
    if (!_active(session)) return false;
    final detail = sent
        ? 'udp_sent'
        : denied
            ? 'local_network_denied'
            : 'udp_send_failed';
    if (sent) _lastWakeAt = DateTime.now();
    _lastError = sent ? null : detail;
    notifyListeners();
    if (!unexpired()) return false;
    final id = Uri.encodeComponent(job['job_id'] as String);
    await session.request(
      '$_wakePath/$id/result',
      body: {'sent': sent, 'detail': detail},
    );
    return true;
  }
}

class _WakeAttempt {
  MdWakeState state = MdWakeState.sending;
  final DateTime at = DateTime.now();
  bool sawOnline = false;
  MdWakeFailure? failure;
  List<String> agents = const [];
}

class MdWake extends ChangeNotifier {
  static final instance = MdWake._();
  MdWake._();

  final _attempts = <String, _WakeAttempt>{};
  Set<String> _knownDevices = const {};

  void _startTracking() => MdDevices.instance.addListener(_updateAttempts);

  bool _online(String peerId) {
    final devices = MdDevices.instance;
    return devices.accountPeers.any(
          (peer) => peer.id == peerId && peer.online,
        ) ||
        devices.byId(peerId)?.online == true;
  }

  void _updateAttempts() {
    var changed = false;
    _attempts.removeWhere((id, attempt) {
      if (_online(id)) {
        attempt.sawOnline = true;
        if (attempt.state != MdWakeState.online) {
          attempt.state = MdWakeState.online;
          attempt.failure = null;
          changed = true;
        }
        return false;
      }
      if (MdDevices.instance.byId(id) == null) return false;
      changed |= attempt.sawOnline;
      return attempt.sawOnline;
    });
    if (changed) notifyListeners();
  }

  DateTime? attemptAt(String peerId) => _attempts[peerId]?.at;

  void clear(String peerId) {
    if (_attempts.remove(peerId) != null) notifyListeners();
  }

  MdWakeState stateOf(String peerId) =>
      _attempts[peerId]?.state ?? MdWakeState.idle;

  MdWakeFailure? failureOf(String peerId) => _attempts[peerId]?.failure;

  List<String> agentsOf(String peerId) => _attempts[peerId]?.agents ?? const [];

  bool hasNetworkInfo(String peerId) => _knownDevices.contains(peerId);

  void _clearSession() {
    if (_attempts.isEmpty && _knownDevices.isEmpty) return;
    _attempts.clear();
    _knownDevices = const {};
    notifyListeners();
  }

  void _setKnownDevices(Set<String> ids) {
    if (setEquals(_knownDevices, ids)) return;
    _knownDevices = ids;
    notifyListeners();
  }

  static const _timeout = Duration(seconds: 150);

  Future<void> wake(String peerId) async {
    if (!isDesktop || isWeb || isTest || peerId.isEmpty) return;
    switch (stateOf(peerId)) {
      case MdWakeState.sending:
      case MdWakeState.sent:
      case MdWakeState.waitingOnline:
        return;
      default:
        break;
    }
    final attempt = _WakeAttempt();
    _attempts[peerId] = attempt;
    notifyListeners();
    final started = Stopwatch()..start();
    bool online() => _online(peerId);
    bool active() =>
        identical(_attempts[peerId], attempt) && !attempt.sawOnline;
    void publish(MdWakeState state, [MdWakeFailure? failure]) {
      if (!active()) return;
      if (state == MdWakeState.online) attempt.sawOnline = true;
      attempt.state = state;
      attempt.failure = failure;
      notifyListeners();
    }

    var local = false;
    try {
      local =
          await bind.mainGetCommon(key: 'md-wake:local:$peerId') == 'udp_sent';
    } catch (_) {
      debugPrint('MyDesk local Wake-on-LAN request failed');
    }
    if (!active()) return;
    if (online()) {
      publish(MdWakeState.online);
      return;
    }
    if (local) {
      publish(MdWakeState.sent);
      publish(MdWakeState.waitingOnline);
    }

    _WakeSession? session;
    try {
      try {
        session = await _WakeSession.load();
      } catch (_) {
        if (!local) rethrow;
      }
      if (!active()) return;
      if (online()) {
        publish(MdWakeState.online);
        return;
      }
      await _waitForWake(
        peerId,
        attempt,
        session,
        local,
        started,
        publish,
        active,
        online,
      );
    } catch (_) {
      if (online()) {
        publish(MdWakeState.online);
      } else {
        publish(MdWakeState.failed, MdWakeFailure.network);
      }
    } finally {
      session?.close();
    }
  }

  Future<void> _waitForWake(
    String peerId,
    _WakeAttempt attempt,
    _WakeSession? session,
    bool local,
    Stopwatch started,
    void Function(MdWakeState, [MdWakeFailure?]) publish,
    bool Function() active,
    bool Function() online,
  ) async {
    String? jobId;
    var failure = MdWakeFailure.network;
    try {
      if (session == null) {
        failure = MdWakeFailure.notLoggedIn;
      } else {
        final response = await session.request(
          _wakePath,
          query: {'target_id': peerId},
          body: {'target_id': peerId},
        );
        jobId = response['job_id'] as String?;
        attempt.agents = List<String>.unmodifiable(
          response['agents'] as List<dynamic>,
        );
        failure = switch (response['reason']) {
          'no_agent' => MdWakeFailure.noAgent,
          'no_network_info' => MdWakeFailure.noNetworkInfo,
          'agent_offline' => MdWakeFailure.agentOffline,
          _ => MdWakeFailure.network,
        };
        if (active()) notifyListeners();
      }
    } on _WakeHttpError catch (error) {
      if (error.status == 401) failure = MdWakeFailure.notLoggedIn;
    } catch (_) {
      failure = MdWakeFailure.network;
    }
    if (!active()) return;
    if (online()) {
      publish(MdWakeState.online);
      return;
    }
    if (jobId == null && !local) {
      publish(MdWakeState.failed, failure);
      return;
    }
    var sent = local;
    while (active() && started.elapsed < _timeout) {
      if (session != null && !session.current) {
        publish(MdWakeState.failed, MdWakeFailure.notLoggedIn);
        return;
      }
      if (online()) {
        publish(MdWakeState.online);
        return;
      }
      if (!sent && jobId != null && session != null) {
        try {
          final remaining = _timeout - started.elapsed;
          final status = await session.request(
            '$_wakePath/${Uri.encodeComponent(jobId)}',
            timeout: remaining < _requestTimeout ? remaining : _requestTimeout,
          );
          if (!active()) return;
          final results =
              (status['results'] as List<dynamic>).cast<Map<String, dynamic>>();
          final next = mdWakeAgentResult(results);
          if (next == MdWakeState.waitingOnline) {
            sent = true;
            publish(MdWakeState.sent);
            publish(MdWakeState.waitingOnline);
          } else if (next == MdWakeState.failed) {
            final awake = online();
            publish(
              awake ? MdWakeState.online : MdWakeState.failed,
              awake ? null : MdWakeFailure.network,
            );
            return;
          }
        } on _WakeHttpError catch (error) {
          if (error.status == 401) {
            publish(MdWakeState.failed, MdWakeFailure.notLoggedIn);
            return;
          }
          if (error.status == 404) {
            publish(
              online() ? MdWakeState.online : MdWakeState.failed,
              online() ? null : MdWakeFailure.agentOffline,
            );
            return;
          }
        } catch (_) {
          // Online status can still confirm wake after losing the job response.
        }
      }
      if (online()) {
        publish(MdWakeState.online);
        return;
      }
      final remaining = _timeout - started.elapsed;
      if (remaining > Duration.zero) {
        await Future<void>.delayed(
          remaining < const Duration(seconds: 3)
              ? remaining
              : const Duration(seconds: 3),
        );
      }
    }
    if (!active()) return;
    final awake = online();
    publish(
      awake ? MdWakeState.online : MdWakeState.failed,
      awake
          ? null
          : sent
              ? MdWakeFailure.timeout
              : MdWakeFailure.agentOffline,
    );
  }
}
