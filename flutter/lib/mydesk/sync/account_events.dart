import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart' show gFFI;
import 'package:flutter_hbb/models/ab_model.dart' show ForcePullAb;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;

import '../devices.dart' show MdDevices;
import '../devices/device_info_sync.dart';
import '../devices/device_names.dart';
import '../security/vault.dart' show MdVault;
import '../server_config.dart' show MdServerSettings;
import '../wake/wake_model.dart' show MdWakeAgent, mdWakeApiAllowed;
import '../wallpaper/wallpaper_service.dart' show MdWallpapers;

/// Report an account change other devices should pick up at once (the
/// address book lives in the upstream API, which cannot report it itself).
void mdAccountEventsBump(String topic) =>
    unawaited(MdAccountEvents.instance._bump(topic));

/// The account change feed (`/api/mydesk/events`): one long poll per device.
/// The server wakes it as soon as any device of the account changes a topic,
/// and only the topics whose versions moved are refetched.
class MdAccountEvents {
  MdAccountEvents._();
  static final instance = MdAccountEvents._();

  static const _requestTimeout = Duration(seconds: 35);
  static const _minBackoff = Duration(seconds: 3);
  static const _maxBackoff = Duration(seconds: 60);
  static const _unsupportedRetry = Duration(minutes: 10);
  static const _idleRetry = Duration(seconds: 30);

  final _client = http.Client();
  bool _started = false;
  Completer<void>? _wake;
  String _scope = '';
  String? _etag;
  String? _epoch;
  Map<String, int>? _versions;

  /// True while the feed answers: periodic fallbacks can slow down.
  bool get healthy => _healthy;
  bool _healthy = false;

  void start() {
    if (_started) return;
    _started = true;
    gFFI.userModel.userName.listen((_) => _kick());
    unawaited(_loop());
  }

  void _kick() {
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _sleep(Duration duration) {
    final wake = _wake ??= Completer<void>();
    return Future.any([wake.future, Future<void>.delayed(duration)]);
  }

  void _reset() {
    _healthy = false;
    _etag = null;
    _epoch = null;
    _versions = null;
  }

  static Future<({Uri server, String token, String scope})?> _account() async {
    final username = gFFI.userModel.userName.value;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (username.isEmpty || token.isEmpty) return null;
    final api = (await bind.mainGetApiServer()).trim();
    final server = Uri.tryParse(api.replaceFirst(RegExp(r'/+$'), ''));
    if (server == null || !mdWakeApiAllowed(server)) return null;
    return (server: server, token: token, scope: '$server|$username|$token');
  }

  static Uri _endpoint(Uri server, {bool wait = false}) => server.replace(
        pathSegments: [...server.pathSegments, 'api', 'mydesk', 'events'],
        queryParameters: wait ? const {'wait': '1'} : null,
      );

  Future<void> _loop() async {
    var backoff = _minBackoff;
    while (true) {
      final account = await _account();
      if (account == null) {
        _reset();
        _scope = '';
        await _sleep(_idleRetry);
        continue;
      }
      if (account.scope != _scope) {
        _reset();
        _scope = account.scope;
      }
      try {
        final etag = _etag;
        final response = await _client.get(
          _endpoint(account.server, wait: etag != null),
          headers: {
            'Authorization': 'Bearer ${account.token}',
            if (etag != null) 'If-None-Match': etag,
          },
        ).timeout(_requestTimeout);
        if (account.scope != _scope) continue;
        switch (response.statusCode) {
          case 200:
            _apply(jsonDecode(response.body) as Map<String, dynamic>);
            _etag = response.headers['etag'];
            _healthy = true;
            backoff = _minBackoff;
          case 304:
            _healthy = true;
            backoff = _minBackoff;
          case 401:
          case 403:
            // Wait for a new sign-in (or retry much later).
            _reset();
            await _sleep(_unsupportedRetry);
          case 404:
            // A server without the feed: the periodic refreshes stay on.
            _reset();
            await _sleep(_unsupportedRetry);
          case 429:
            _healthy = false;
            final retry = int.tryParse(response.headers['retry-after'] ?? '');
            await _sleep(Duration(seconds: (retry ?? 30).clamp(3, 600)));
          default:
            throw StateError('HTTP ${response.statusCode}');
        }
      } catch (_) {
        _healthy = false;
        await _sleep(backoff);
        backoff = backoff * 2 > _maxBackoff ? _maxBackoff : backoff * 2;
      }
    }
  }

  void _apply(Map<String, dynamic> json) {
    final epoch = json['epoch'] as String?;
    final raw = json['v'];
    if (raw is! Map) return;
    final versions = {
      for (final entry in raw.entries)
        if (entry.value is num)
          entry.key as String: (entry.value as num).toInt()
    };
    final previous = _versions;
    final previousEpoch = _epoch;
    _versions = versions;
    _epoch = epoch;
    // The first answer is the baseline: startup already loaded everything.
    if (previous == null) return;
    final changed = epoch != previousEpoch
        ? versions.keys
        : versions.keys.where((topic) => versions[topic] != previous[topic]);
    for (final topic in changed.toList()) {
      _handle(topic);
    }
  }

  void _handle(String topic) {
    try {
      switch (topic) {
        case 'ab':
          if (gFFI.userModel.isLogin) {
            unawaited(
                gFFI.abModel.pullAb(force: ForcePullAb.current, quiet: true));
          }
        case 'names':
          unawaited(MdDeviceNames.instance.pull());
        case 'info':
          unawaited(MdDeviceInfo.instance
              .sync(MdDevices.instance.selfId, force: true));
        case 'wallpaper':
          MdWallpapers.instance.refreshRemote(changed: true);
        case 'config':
          unawaited(MdServerSettings.instance.sync(quiet: true));
        case 'wake':
          MdWakeAgent.instance.refreshNow();
        case 'devices':
          unawaited(MdDevices.instance.refreshAccount());
        case 'vault':
          unawaited(MdVault.instance.refresh());
      }
    } catch (error) {
      debugPrint('account event $topic: $error');
    }
  }

  Future<void> _bump(String topic) async {
    try {
      final account = await _account();
      if (account == null) return;
      await _client
          .post(
            _endpoint(account.server),
            headers: {
              'Authorization': 'Bearer ${account.token}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'topic': topic}),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      // Best effort: other devices still refresh on their fallback timers.
    }
  }
}
