import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common.dart'
    show DesktopType, desktopType, isMacOS, isTest, isWeb, isWindows;
import 'package:flutter_hbb/models/platform_model.dart' show bind, platformFFI;

class MdNativeDeviceServices {
  static const _bridge = 'md-native-device-services';
  static const _events = 'md-native-account-events';
  static bool? _optIn;
  static final _listeners = <String>{};
  static final _pending =
      <int, ({String origin, Completer<Object?> completer})>{};
  static int _lastId = 0;

  static bool get enabled =>
      !isWeb && !isTest && (isMacOS || isWindows) && (_optIn ??= _readOptIn());

  static bool _readOptIn() {
    try {
      return bind.mainGetLocalOption(key: 'md-native-core') == 'Y' &&
          bind.mainGetCommonSync(key: '$_bridge-available') == 'Y';
    } catch (_) {
      return false;
    }
  }

  static String get scope {
    try {
      return bind.mainGetCommonSync(key: '$_bridge-scope');
    } catch (_) {
      return '';
    }
  }

  static String get apiScope =>
      bind.mainGetCommonSync(key: '$_bridge-api-scope');

  static Future<String?> sessionWallpaper(String id, String origin) async {
    if (origin.isEmpty || origin != scope || desktopType == DesktopType.main) {
      return null;
    }
    try {
      final input = jsonEncode({'scope': origin, 'op': 'get', 'id': id});
      final jpeg = await bind.mainGetCommon(key: 'md-native-wallpaper:$input');
      return origin == scope && jpeg.isNotEmpty ? jpeg : null;
    } catch (_) {
      return null;
    }
  }

  static Future<Object?> request(
    String service,
    String origin,
    Map<String, Object?> input, {
    Duration timeout = const Duration(seconds: 90),
    Set<int>? wakeRequests,
  }) async {
    if (origin.isEmpty || origin != scope) return null;
    if (_listeners.add(service)) {
      platformFFI.registerEventHandler(service, service, (event) async {
        final pending = _pending[event['requestId']];
        if (pending == null || pending.completer.isCompleted) return;
        pending.completer.complete(
            pending.origin == event['scope'] ? event['value'] : null);
      });
    }
    final id = ++_lastId;
    final completer = Completer<Object?>();
    _pending[id] = (origin: origin, completer: completer);
    try {
      final payload = jsonEncode({'scope': origin, ...input});
      if (wakeRequests == null) {
        await bind.mainSetCommon(key: '$service:$id', value: payload);
      } else {
        wakeRequests.add(id);
        bind.mainGetCommonSync(key: '$service:$id:$payload');
      }
      final value = await completer.future.timeout(timeout);
      return origin == scope ? value : null;
    } catch (_) {
      return null;
    } finally {
      _pending.remove(id);
      if (wakeRequests?.remove(id) == true && !completer.isCompleted) {
        _cancelWake([id]);
      }
    }
  }

  static void cancelWake(Set<int>? requests) {
    if (requests == null || requests.isEmpty) return;
    _cancelWake(requests);
    requests.clear();
  }

  static void _cancelWake(Iterable<int> ids) {
    try {
      bind.mainGetCommonSync(
          key: 'md-native-power-wake-cancel:${jsonEncode(ids.toList())}');
    } catch (_) {
      // The bounded Rust request still expires.
    }
  }

  static void listenToEvents(void Function(Map<String, dynamic>) onEvent) {
    platformFFI.registerEventHandler(_events, _events, (event) async {
      if (event['scope'] == scope) onEvent(event);
    });
    wakeEvents();
  }

  static void wakeEvents() => unawaited(_send(_events));

  static void reportSessionEnded(String id, String? type) {
    final origin = scope;
    if (origin.isEmpty) return;
    unawaited(_send('md-native-remote-session-ended',
        jsonEncode({'scope': origin, 'id': id, 'type': type})));
  }

  static Future<void> bumpEvent(String topic) async {
    final origin = scope;
    if (origin.isNotEmpty) {
      await _send('$_events-bump', jsonEncode([origin, topic]));
    }
  }

  static Future<void> _send(String key, [String value = '']) async {
    try {
      await bind.mainSetCommon(key: key, value: value);
    } catch (_) {
      // These notifications are best effort.
    }
  }
}
