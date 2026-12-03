import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

import '../devices.dart';
import 'magic_packet.dart';

enum MdWakeState { idle, sending, sent, waitingOnline, online, failed }

enum MdWakeFailure {
  noAgent,
  noNetworkInfo,
  agentOffline,
  timeout,
  network,
  notLoggedIn
}

const _prefix = '/api/mydesk';
const _agentPath = '$_prefix/wake-agent';
const _wakePath = '$_prefix/wake';
const _networkIndex = '$_prefix/devices/network';
const _presenceInterval = Duration(seconds: 10);

String _token() => bind.mainGetLocalOption(key: 'access_token');

class _WakeHttpError implements Exception {
  const _WakeHttpError(this.status);
  final int status;
}

class _WakeSession {
  const _WakeSession(this.user, this.token, this.server, this.deviceId);

  final String user;
  final String token;
  final String server;
  final String deviceId;

  bool get current =>
      user == gFFI.userModel.userName.value && token == _token();

  bool matches(_WakeSession other) =>
      user == other.user &&
      token == other.token &&
      server == other.server &&
      deviceId == other.deviceId;

  static Future<_WakeSession?> load() async {
    final user = gFFI.userModel.userName.value;
    final token = _token();
    if (user.isEmpty || token.isEmpty) return null;
    final server =
        (await bind.mainGetApiServer()).trim().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(server);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.host == 'admin.rustdesk.com') {
      throw const FormatException('MyDesk API server unavailable');
    }
    final deviceId = await bind.mainGetMyId();
    final session = _WakeSession(user, token, server, deviceId);
    return session.current ? session : null;
  }

  Future<Map<String, dynamic>> request(
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    bool put = false,
  }) async {
    if (!current) throw const _WakeHttpError(401);
    final uri = Uri.parse('$server$path').replace(queryParameters: query);
    final headers = {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
    };
    final http.Response response;
    if (body == null) {
      response = await http.get(uri, headers: headers);
    } else if (put) {
      response = await http.put(uri, headers: headers, body: jsonEncode(body));
    } else {
      response = await http.post(uri, headers: headers, body: jsonEncode(body));
    }
    if (!current) throw const _WakeHttpError(401);
    if (response.statusCode != 200) throw _WakeHttpError(response.statusCode);
    return jsonDecode(decode_http_response(response)) as Map<String, dynamic>;
  }
}

class MdWakeAgent extends ChangeNotifier {
  static final instance = MdWakeAgent._();
  MdWakeAgent._();

  static const _preference = 'mydesk-wake-agent';
  bool _started = false;
  bool _enabled = false;
  bool _syncing = false;
  bool _polling = false;
  _WakeSession? _session;
  bool? _declaredEnabled;
  String? _reportedInterfaces;
  DateTime? _reportAt;
  DateTime? _indexAt;
  DateTime? _lastWakeAt;
  String? _lastError;
  Future<void> _preferenceWrite = Future<void>.value();

  bool get enabled => _enabled;
  bool get running => _polling && _enabled && _session?.current == true;
  DateTime? get lastWakeAt => _lastWakeAt;
  String? get lastError => _lastError;

  void start() {
    if (_started || !isDesktop || isWeb || isTest) return;
    _started = true;
    _enabled = bind.mainGetLocalOption(key: _preference) == 'Y';
    gFFI.userModel.userName.listen((_) {
      MdWake.instance._clearSession();
      notifyListeners();
      unawaited(_sync());
    });
    Timer.periodic(_presenceInterval, (_) => unawaited(_sync()));
    unawaited(_sync());
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    start();
    if (!_started || _enabled == value) return;
    _enabled = value;
    _lastError = null;
    notifyListeners();
    _preferenceWrite = _preferenceWrite.then((_) async {
      try {
        await bind.mainSetLocalOption(
            key: _preference, value: value ? 'Y' : '');
      } catch (_) {
        _setError('preference_write_failed');
      }
    });
    unawaited(_sync());
    await _preferenceWrite;
  }

  void _setError(String? error) {
    if (_lastError == error) return;
    _lastError = error;
    notifyListeners();
  }

  bool _active(_WakeSession session) =>
      _enabled && identical(_session, session) && session.current;

  void _changeSession(_WakeSession? session) {
    final hadSession = _session != null;
    _session = session;
    _declaredEnabled = null;
    _reportedInterfaces = null;
    _reportAt = null;
    _indexAt = null;
    _lastWakeAt = null;
    _lastError = null;
    if (hadSession) MdWake.instance._clearSession();
    notifyListeners();
  }

  Future<void> _sync() async {
    if (_syncing) return;
    _syncing = true;
    try {
      final _WakeSession? loaded;
      try {
        loaded = await _WakeSession.load();
      } catch (_) {
        if (_session != null) _changeSession(null);
        rethrow;
      }
      if (loaded == null) {
        if (_session != null) _changeSession(null);
        return;
      }
      if (_session?.matches(loaded) != true) _changeSession(loaded);
      final session = _session;
      if (session == null) return;
      await Future.wait([_syncAgent(session), _syncNetwork(session)]);
    } catch (_) {
      if (_enabled) _setError('sync_unavailable');
    } finally {
      _syncing = false;
    }
  }

  Future<void> _syncAgent(_WakeSession session) async {
    if (session.deviceId.isEmpty) return;
    if (_declaredEnabled != _enabled) {
      final desired = _enabled;
      await session.request(_agentPath, put: true, body: {
        'device_id': session.deviceId,
        'enabled': desired,
      });
      _declaredEnabled = desired;
    }
    if (_active(session) && _declaredEnabled == true && !_polling) {
      unawaited(_poll(session));
    }
  }

  Future<void> _syncNetwork(_WakeSession session) async {
    try {
      await _reportNetwork(session);
    } finally {
      await _refreshIndex(session);
    }
  }

  Future<void> _reportNetwork(_WakeSession session) async {
    if (session.deviceId.isEmpty) return;
    final snapshot = await bind.mainGetCommon(key: 'md-wake:interfaces');
    final now = DateTime.now();
    final last = _reportAt;
    if (snapshot == _reportedInterfaces &&
        last != null &&
        now.difference(last) < const Duration(minutes: 30)) {
      return;
    }
    final id = Uri.encodeComponent(session.deviceId);
    final hostname =
        Platform.localHostname.replaceFirst(RegExp(r'\.local$'), '');
    await session.request('$_prefix/devices/$id/network', put: true, body: {
      'device_id': session.deviceId,
      'name': String.fromCharCodes(hostname.runes.take(150)),
      'interfaces': jsonDecode(snapshot),
    });
    _reportedInterfaces = snapshot;
    _reportAt = now;
    _indexAt = null;
  }

  Future<void> _refreshIndex(_WakeSession session) async {
    final now = DateTime.now();
    final last = _indexAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    final response = await session.request(_networkIndex);
    MdWake.instance._setKnownDevices(
        (response['device_ids'] as List<dynamic>).cast<String>().toSet());
    _indexAt = now;
  }

  Future<void> _poll(_WakeSession session) async {
    _polling = true;
    notifyListeners();
    try {
      while (_active(session)) {
        final response = await session.request('$_agentPath/poll',
            query: {'device_id': session.deviceId});
        if (!_active(session)) break;
        if (_lastError == 'poll_unavailable' ||
            _lastError == 'sync_unavailable') {
          _setError(null);
        }
        final elapsed = Stopwatch()..start();
        for (final job in (response['jobs'] as List<dynamic>)
            .cast<Map<String, dynamic>>()) {
          if (!_active(session)) break;
          final ttl = Duration(milliseconds: (job['ttl_ms'] as int));
          await _send(session, job, () => elapsed.elapsed < ttl);
        }
      }
    } on _WakeHttpError catch (error) {
      if (_active(session)) {
        if (error.status == 404) _declaredEnabled = null;
        _setError('poll_unavailable');
      }
    } catch (_) {
      if (_active(session)) _setError('poll_unavailable');
    } finally {
      _polling = false;
      notifyListeners();
    }
  }

  Future<void> _send(_WakeSession session, Map<String, dynamic> job,
      bool Function() unexpired) async {
    if (!unexpired()) return;
    var sent = false;
    try {
      final snapshot = await bind.mainGetCommon(key: 'md-wake:interfaces');
      final localBroadcasts = (jsonDecode(snapshot) as List<dynamic>)
          .map((row) => row['broadcast'] as String)
          .toSet();
      final destinations = <String, Set<String>>{};
      for (final packet in job['packets'] as List<dynamic>) {
        final mac = packet['mac'] as String;
        final broadcast = packet['broadcast'] as String;
        final addresses =
            destinations.putIfAbsent(mac, () => {'255.255.255.255'});
        if (localBroadcasts.contains(broadcast)) addresses.add(broadcast);
      }
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      try {
        socket.broadcastEnabled = true;
        final packets = destinations.map((mac, addresses) => MapEntry(
            buildWakeMagicPacket(mac),
            addresses.map(InternetAddress.new).toList()));
        for (var round = 0;
            round < 3 && _active(session) && unexpired();
            round++) {
          if (round > 0) {
            await Future<void>.delayed(const Duration(milliseconds: 300));
            if (!_active(session) || !unexpired()) break;
          }
          for (final entry in packets.entries) {
            for (final address in entry.value) {
              for (final port in const [9, 7]) {
                try {
                  if (socket.send(entry.key, address, port) ==
                      entry.key.length) {
                    sent = true;
                  }
                } on SocketException {
                  // Other local routes and ports can still accept the packet.
                }
              }
            }
          }
        }
      } finally {
        socket.close();
      }
    } catch (_) {
      sent = false;
    }
    if (!_active(session) || !unexpired()) return;
    if (sent) _lastWakeAt = DateTime.now();
    _lastError = sent ? null : 'udp_send_failed';
    notifyListeners();
    final id = Uri.encodeComponent(job['job_id'] as String);
    try {
      await session.request('$_wakePath/$id/result', body: {
        'sent': sent,
        'detail': sent ? 'udp_sent' : 'udp_send_failed'
      });
    } on _WakeHttpError catch (error) {
      if (error.status != 404) rethrow;
    }
  }
}

class _WakeAttempt {
  MdWakeState state = MdWakeState.sending;
  MdWakeFailure? failure;
  List<String> agents = const [];
}

class MdWake extends ChangeNotifier {
  static final instance = MdWake._();
  MdWake._();

  final _attempts = <String, _WakeAttempt>{};
  Set<String> _knownDevices = const {};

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
    final devices = MdDevices.instance;
    bool online() =>
        devices.accountPeers.any((peer) => peer.id == peerId && peer.online) ||
        devices.byId(peerId)?.online == true;
    void publish(MdWakeState state, [MdWakeFailure? failure]) {
      attempt.state = state;
      attempt.failure = failure;
      notifyListeners();
    }

    var local = false;
    try {
      if (await bind.mainGetCommon(key: 'md-wake:has-mac:$peerId') == 'true') {
        await bind.mainWol(id: peerId);
        local = true;
      }
    } catch (_) {
      debugPrint('MyDesk local Wake-on-LAN request failed');
    }

    _WakeSession? session;
    String? jobId;
    var failure = MdWakeFailure.network;
    try {
      session = await _WakeSession.load();
      if (session == null) {
        failure = MdWakeFailure.notLoggedIn;
      } else {
        // The native HTTP bridge tracks in-flight requests by URL.
        final response = await session.request(_wakePath,
            query: {'target_id': peerId},
            body: {'target_id': peerId}).timeout(_timeout - started.elapsed);
        jobId = response['job_id'] as String?;
        attempt.agents =
            List<String>.unmodifiable(response['agents'] as List<dynamic>);
        failure = switch (response['reason']) {
          'no_agent' => MdWakeFailure.noAgent,
          'no_network_info' => MdWakeFailure.noNetworkInfo,
          'agent_offline' => MdWakeFailure.agentOffline,
          _ => MdWakeFailure.network,
        };
      }
    } on _WakeHttpError catch (error) {
      if (error.status == 401) failure = MdWakeFailure.notLoggedIn;
    } catch (_) {
      failure = MdWakeFailure.network;
    }
    if (online()) {
      publish(MdWakeState.online);
      return;
    }
    if (jobId == null && !local) {
      publish(MdWakeState.failed, failure);
      return;
    }
    if (local) publish(MdWakeState.sent);
    publish(MdWakeState.waitingOnline);

    var sent = local;
    while (started.elapsed < _timeout) {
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
          final status = await session
              .request('$_wakePath/${Uri.encodeComponent(jobId)}')
              .timeout(_timeout - started.elapsed);
          final results =
              (status['results'] as List<dynamic>).cast<Map<String, dynamic>>();
          if (results.any((result) => result['sent'] == true)) {
            sent = true;
            publish(MdWakeState.sent);
            publish(MdWakeState.waitingOnline);
          } else if (results.every((result) => result['sent'] == false)) {
            final awake = online();
            publish(awake ? MdWakeState.online : MdWakeState.failed,
                awake ? null : MdWakeFailure.network);
            return;
          }
        } on _WakeHttpError catch (error) {
          if (error.status == 401) {
            publish(MdWakeState.failed, MdWakeFailure.notLoggedIn);
            return;
          }
          if (error.status == 404) jobId = null;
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
        await Future<void>.delayed(remaining < const Duration(seconds: 3)
            ? remaining
            : const Duration(seconds: 3));
      }
    }
    final awake = online();
    publish(awake ? MdWakeState.online : MdWakeState.failed,
        awake ? null : MdWakeFailure.timeout);
  }
}
