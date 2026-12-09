import 'dart:async';
import '../sync/account_events.dart' show MdAccountEvents;
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
  limitExceeded,
  rateLimited,
  tooManyPolls,
}

const _prefix = '/api/mydesk';
const _agentPath = '$_prefix/wake-agent';
const _wakePath = '$_prefix/wake';
const _networkIndex = '$_prefix/devices/network';
const _wakeAvailability = '$_wakePath/availability';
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
  'forbidden',
  'limit_exceeded',
  'invalid_interface',
  'rate_limited',
  'too_many_polls',
};

String _token() => bind.mainGetLocalOption(key: 'access_token');

String _fingerprint(String server, String value) =>
    sha256.convert(utf8.encode('$server\n$value')).toString();

String _server(String value) => value.trim().replaceFirst(RegExp(r'/+$'), '');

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

@visibleForTesting
Duration mdWakeRetryAfter(String? header) {
  final seconds = int.tryParse(header?.trim() ?? '', radix: 10);
  if (seconds == null || seconds < 0 || seconds > 0xffffffff) {
    return Duration.zero;
  }
  return Duration(seconds: seconds);
}

@visibleForTesting
Map<String, dynamic>? mdWakeJsonObject(String raw) {
  try {
    final data = jsonDecode(raw);
    return data is Map<String, dynamic> ? data : null;
  } on FormatException {
    return null;
  }
}

class _WakeHttpError implements Exception {
  const _WakeHttpError(this.status, {this.code, this.retryAt});
  final int status;
  final String? code;
  final DateTime? retryAt;
}

class _WakeSession {
  _WakeSession(this.user, this.token, this.server, this.deviceId);

  final String user;
  final String token;
  final String server;
  final String deviceId;
  HttpClient? _client;
  HttpClient? _metadataClient;
  _WakeHttpError? _rateLimit;
  _WakeHttpError? _pollLimit;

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

  static Future<_WakeSession?> load({String? apiServer}) async {
    final user = gFFI.userModel.userName.value;
    final token = _token();
    if (user.isEmpty || token.isEmpty) return null;
    final server = _server(apiServer ?? await bind.mainGetApiServer());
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
    final limit = _rateLimit;
    final now = DateTime.now();
    if (limit != null && limit.retryAt?.isAfter(now) == true) throw limit;
    final pollLimit = _pollLimit;
    if (path == '$_agentPath/poll' &&
        pollLimit != null &&
        pollLimit.retryAt?.isAfter(now) == true) {
      throw pollLimit;
    }
    final uri = Uri.parse('$server$path').replace(queryParameters: query);
    final metadata = path == _networkIndex ||
        path == _wakeAvailability ||
        path.endsWith('/network');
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
        final status = response.statusCode;
        if (status == 429) {
          final retryAt = DateTime.now().add(
            mdWakeRetryAfter(
                response.headers.value(HttpHeaders.retryAfterHeader)),
          );
          final data = mdWakeJsonObject(
            await const Utf8Decoder(allowMalformed: true).bind(response).join(),
          );
          final code = data?['error'] == 'too_many_polls'
              ? 'too_many_polls'
              : 'rate_limited';
          final error = _WakeHttpError(status, code: code, retryAt: retryAt);
          if (code == 'too_many_polls') {
            _pollLimit = error;
          } else if (_rateLimit?.retryAt?.isAfter(retryAt) != true) {
            _rateLimit = error;
          }
          throw error;
        }
        if (status == 401) {
          client.close(force: true);
        } else {
          await response.drain<void>();
        }
        throw _WakeHttpError(status,
            code: status == 409 ? 'limit_exceeded' : null);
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

class _WakeJobResult {
  _WakeJobResult(this.detail)
      : expires = DateTime.now().add(
          const Duration(seconds: 150),
        );
  final String detail;
  final DateTime expires;
  bool acknowledged = false;
  bool get sent => detail == 'udp_sent';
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
  bool _foregroundAllowed = true;
  _WakeSession? _session;
  bool? _declaredEnabled;
  String? _unauthorizedToken;
  DateTime? _retryAt;
  Duration _backoff = const Duration(seconds: 3);
  final _handledJobs = <String, _WakeJobResult>{};
  final _random = Random();
  bool _activity = false;
  String? _reportedInterfaces;
  DateTime? _reportAt;
  DateTime? _indexAt;
  DateTime? _availabilityAt;
  DateTime? _lastWakeAt;
  String? _lastError;
  String? _reportError;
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
  String? get lastError =>
      _lastError ??
      _reportError ??
      (_enabled &&
              _hostedInBackground &&
              !_backgroundRunning &&
              !_loggingOut &&
              _session?.current == true
          ? 'starting'
          : null);

  /// The account feed reported a 唤醒 change on another device.
  void refreshNow() {
    if (!_started) return;
    _indexAt = null;
    _availabilityAt = null;
    unawaited(_sync());
  }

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
    // With the background worker running the agent, this side only reads
    // 唤醒 availability: the account feed pushes changes ('wake'), so a
    // healthy feed leaves a 1-minute fallback (was every 10 s).
    var ticks = 0;
    Timer.periodic(_presenceInterval, (_) {
      if (_hostedInBackground &&
          MdAccountEvents.instance.healthy &&
          ++ticks % 6 != 0) {
        return;
      }
      unawaited(_sync());
    });
    unawaited(_sync());
    notifyListeners();
  }

  Future<void> rememberLogin(String token, String user) async {
    if (!isDesktop || isWeb || isTest || _loggingOut) return;
    try {
      await rememberAccount(await bind.mainGetApiServer(), token, user);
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
        token != _token() ||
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

  Future<void> beforeLogout({String? apiServer}) async {
    if (!isDesktop || isWeb || isTest) return;
    _loggingOut = true;
    final old = _session;
    old?.close();
    try {
      _WakeSession? session;
      try {
        session = old?.current == true &&
                (apiServer == null || old?.server == _server(apiServer))
            ? old
            : await _WakeSession.load(apiServer: apiServer);
        if (!identical(session, old) && session?.authenticated != true) {
          session = null;
        }
      } finally {
        await bind.mainSetLocalOption(key: _accountOption, value: '');
      }
      if (session != null &&
          _unauthorizedToken != session.token &&
          (bind.mainGetLocalOption(key: session.preference) == 'Y' ||
              (identical(session, old) &&
                  (_enabled || _declaredEnabled == true)))) {
        await _unregister(session);
      }
    } catch (_) {
      _setError('sync_unavailable');
    } finally {
      _unauthorizedToken = null;
      _changeSession(null);
      try {
        await _setActivity(false);
      } catch (_) {
        _setError('sync_unavailable');
      }
    }
  }

  void afterLogout() {
    _loggingOut = false;
    if (_started) unawaited(_sync());
  }

  Future<void> _unregister(_WakeSession old) async {
    final cleanup = _WakeSession(old.user, old.token, old.server, old.deviceId)
      .._rateLimit = old._rateLimit;
    try {
      await cleanup.request(
        _agentPath,
        put: true,
        unregister: true,
        timeout: const Duration(seconds: 3),
        body: {'device_id': cleanup.deviceId, 'enabled': false},
      );
    } on _WakeHttpError catch (error) {
      if (error.status != 401 && error.status != 403 && error.status != 404) {
        rethrow;
      }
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
    _resetBackoff();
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
    _resetBackoff();
    unawaited(_sync());
  }

  void _setError(String? error) {
    if (_lastError == error) return;
    _lastError = error;
    notifyListeners();
  }

  bool _active(_WakeSession session) =>
      !_hostedInBackground &&
      _foregroundAllowed &&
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
    _resetBackoff();
    if (session == null || _unauthorizedToken != session.token) {
      _unauthorizedToken = null;
    }
    _handledJobs.clear();
    _declaredEnabled = null;
    _backgroundRunning = false;
    _reportedInterfaces = null;
    _reportAt = null;
    _reportError = null;
    _indexAt = null;
    _availabilityAt = null;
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
      final session = _session;
      await _setActivity(session != null &&
          _active(session) &&
          _unauthorizedToken != session.token);
      if (session == null || !session.current || _loggingOut) return;
      if (_unauthorizedToken == session.token) {
        _setError('unauthorized');
        return;
      }
      final retryAt = _retryAt;
      if (retryAt?.isAfter(DateTime.now()) == true) return;
      if (_hostedInBackground || !_foregroundAllowed) {
        await _refreshIndex(session);
      } else {
        await _syncNetwork(session);
        await _syncAgent(session);
      }
      await _refreshAvailability(session);
      if (_retryAt == retryAt) {
        _resetBackoff();
        if (_lastError == 'sync_unavailable' ||
            (!_enabled && _lastError == 'rate_limited')) {
          _setError(null);
        }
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

  void _resetBackoff() {
    _retryAt = null;
    _backoff = const Duration(seconds: 3);
  }

  void _requestFailed(_WakeSession session, Object error, String code) {
    if (error is _WakeHttpError && error.status == 401) {
      _unauthorizedToken = session.token;
      session.close();
      _setError('unauthorized');
      unawaited(_sync());
      return;
    }
    if (_unauthorizedToken == session.token) return;
    final now = DateTime.now();
    final serverRetry = error is _WakeHttpError ? error.retryAt : null;
    final retry = error is _WakeHttpError && error.status == 409
        ? const Duration(minutes: 5)
        : _backoff;
    final localRetry = now.add(retry);
    _retryAt =
        (serverRetry?.isAfter(localRetry) == true ? serverRetry! : localRetry)
            .add(Duration(milliseconds: _random.nextInt(1000)));
    _backoff = Duration(seconds: (_backoff.inSeconds * 2).clamp(3, 300));
    _setError(error is _WakeHttpError
        ? error.code ?? (error.status == 403 ? 'forbidden' : code)
        : code);
  }

  Future<void> _refreshBackground() async {
    final raw = await bind.mainGetCommon(key: 'md-wake:background');
    final hosted = raw.isNotEmpty;
    final allowed = !hosted &&
        await bind.mainGetCommon(key: 'md-wake:foreground-allowed') == 'true';
    final data = hosted ? mdWakeJsonObject(raw) : null;
    final session = _session;
    final status =
        session != null && data?['account_binding'] == session.accountBinding
            ? data
            : null;
    final running = status?['running'] == true;
    final lastWake = status?['last_wake_ms'];
    final timestamp =
        lastWake is int && lastWake >= 0 && lastWake <= 8640000000000000
            ? DateTime.fromMillisecondsSinceEpoch(lastWake)
            : null;
    final rawError = status?['error'];
    final error = _agentErrors.contains(rawError) ? rawError as String : null;
    if (error == 'unauthorized' && session != null) {
      _unauthorizedToken = session.token;
      session.close();
    }
    if (_hostedInBackground != hosted || _foregroundAllowed != allowed) {
      _hostedInBackground = hosted;
      _foregroundAllowed = allowed;
      if (!hosted && !allowed && _polling) session?.close();
      _declaredEnabled = null;
      _reportedInterfaces = null;
      _reportAt = null;
      _reportError = null;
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
    if (session.deviceId.isEmpty ||
        _polling ||
        _loggingOut ||
        !_foregroundAllowed) {
      return;
    }
    if (await bind.mainGetCommon(key: 'md-wake:acquire') != 'true') return;
    var polling = false;
    try {
      if (!session.current || _loggingOut) return;
      if (_declaredEnabled != _enabled) {
        final desired = _enabled;
        if (desired && !session.authenticated) return;
        try {
          await session.request(
            _agentPath,
            put: true,
            body: {'device_id': session.deviceId, 'enabled': desired},
          );
          _declaredEnabled = desired;
        } on _WakeHttpError catch (error) {
          if (error.status != 403 || desired) rethrow;
          _declaredEnabled = null;
        }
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
    final interval = _reportError == 'forbidden'
        ? const Duration(seconds: 30)
        : const Duration(minutes: 30);
    if (snapshot == _reportedInterfaces &&
        last != null &&
        now.difference(last) < interval) {
      return;
    }
    final id = Uri.encodeComponent(session.deviceId);
    final hostname = Platform.localHostname.replaceFirst(
      RegExp(r'\.local$'),
      '',
    );
    String? reportError;
    try {
      await session.request(
        '$_prefix/devices/$id/network',
        put: true,
        body: {
          'device_id': session.deviceId,
          'name': String.fromCharCodes(hostname.runes.take(150)),
          'interfaces': interfaces,
        },
      );
    } on _WakeHttpError catch (error) {
      switch (error.status) {
        case 400:
          reportError = 'invalid_interface';
        case 403:
          reportError = 'forbidden';
        case 409:
          reportError = 'limit_exceeded';
        default:
          rethrow;
      }
    }
    if (_reportError != reportError) {
      _reportError = reportError;
      notifyListeners();
    }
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

  Future<void> _refreshAvailability(_WakeSession session) async {
    if (_loggingOut || !session.current) return;
    final now = DateTime.now();
    final last = _availabilityAt;
    if (last != null && now.difference(last) < _presenceInterval) return;
    _availabilityAt = now;
    try {
      final response = await session.request(
        _wakeAvailability,
        timeout: const Duration(seconds: 4),
      );
      if (!_loggingOut && session.current) {
        final devices = response['devices'] as Map<String, dynamic>;
        MdWake.instance._setAvailability({
          for (final entry in devices.entries)
            if (entry.value == true) entry.key,
        });
      }
    } catch (_) {
      // Let the snapshot expire if sync cannot confirm current availability.
    }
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
          if ((error.status == 403 || error.status == 404) &&
              _active(session)) {
            _declaredEnabled = null;
          }
          rethrow;
        }
        if (!_active(session)) break;
        final received = Stopwatch()..start();
        for (final job in (response['jobs'] as List<dynamic>)
            .cast<Map<String, dynamic>>()) {
          if (!_active(session)) break;
          final ttl = Duration(milliseconds: job['ttl_ms'] as int);
          if (received.elapsed >= ttl) continue;
          final id = job['job_id'] as String;
          final now = DateTime.now();
          _handledJobs.removeWhere((_, result) => !result.expires.isAfter(now));
          var result = _handledJobs[id];
          if (result == null) {
            result = await _send(session, job, () => received.elapsed < ttl);
            if (result == null) break;
            if (_handledJobs.length >= 512) {
              _handledJobs.remove(_handledJobs.keys.first);
            }
            _handledJobs[id] = result;
          }
          if (result.acknowledged ||
              !_active(session) ||
              received.elapsed >= ttl) {
            continue;
          }
          try {
            await session.request(
              '$_wakePath/${Uri.encodeComponent(id)}/result',
              body: {'sent': result.sent, 'detail': result.detail},
              timeout: const Duration(seconds: 3),
            );
            result.acknowledged = true;
          } on _WakeHttpError catch (error) {
            if (error.status == 401 || error.status == 429) rethrow;
            if (error.status == 404) {
              result.acknowledged = true;
            } else {
              debugPrint('MyDesk wake result could not be reported');
            }
          } catch (_) {
            debugPrint('MyDesk wake result could not be reported');
          }
        }
        if (!_active(session)) break;
        _resetBackoff();
        if (_lastError == 'poll_unavailable' ||
            _lastError == 'sync_unavailable' ||
            _lastError == 'forbidden' ||
            _lastError == 'too_many_polls' ||
            _lastError == 'rate_limited' ||
            _lastError == 'limit_exceeded') {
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

  Future<_WakeJobResult?> _send(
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
    if (!_active(session)) return null;
    final detail = sent
        ? 'udp_sent'
        : denied
            ? 'local_network_denied'
            : 'udp_send_failed';
    if (sent) _lastWakeAt = DateTime.now();
    _lastError = sent ? null : detail;
    notifyListeners();
    return _WakeJobResult(detail);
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
  Set<String> _availableDevices = const {};
  Timer? _availabilityExpiry;
  (String, _WakeHttpError)? _createLimit;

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

  bool hasWakeAgent(String peerId) => _availableDevices.contains(peerId);

  void _clearSession() {
    _createLimit = null;
    _availabilityExpiry?.cancel();
    _availabilityExpiry = null;
    if (_attempts.isEmpty &&
        _knownDevices.isEmpty &&
        _availableDevices.isEmpty) {
      return;
    }
    _attempts.clear();
    _knownDevices = const {};
    _availableDevices = const {};
    notifyListeners();
  }

  void _setKnownDevices(Set<String> ids) {
    if (setEquals(_knownDevices, ids)) return;
    _knownDevices = ids;
    notifyListeners();
  }

  void _setAvailability(Set<String> devices) {
    _availabilityExpiry?.cancel();
    _availabilityExpiry = Timer(const Duration(seconds: 25), () {
      if (_availableDevices.isEmpty) return;
      _availableDevices = const {};
      notifyListeners();
    });
    if (setEquals(_availableDevices, devices)) return;
    _availableDevices = devices;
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
        if (session?.authenticated != true) session = null;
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
        final limit = _createLimit;
        if (limit != null &&
            limit.$1 == session.accountBinding &&
            limit.$2.retryAt?.isAfter(DateTime.now()) == true) {
          throw limit.$2;
        }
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
      if (session != null && error.status == 429) {
        _createLimit = (session.accountBinding, error);
      }
      failure = switch (error.status) {
        401 => MdWakeFailure.notLoggedIn,
        409 => MdWakeFailure.limitExceeded,
        429 when error.code == 'too_many_polls' => MdWakeFailure.tooManyPolls,
        429 => MdWakeFailure.rateLimited,
        _ => MdWakeFailure.network,
      };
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
      if (!sent &&
          jobId != null &&
          session != null &&
          session._rateLimit?.retryAt?.isAfter(DateTime.now()) != true) {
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
