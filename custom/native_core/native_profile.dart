import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

class MdNativeProfile {
  static const _event = 'md-native-profile';
  static const _stale = {'result': 'stale'};
  static const _network = {'result': 'network'};
  static final _pending = <int, Completer<Map<String, dynamic>>>{};
  static int _lastId = 0;
  static bool? _optIn;

  static bool get enabled =>
      !isWeb &&
      !isTest &&
      (isMacOS || isWindows) &&
      desktopType == DesktopType.main &&
      (_optIn ??= _readOptIn());

  static bool _readOptIn() {
    try {
      return bind.mainGetLocalOption(key: 'md-native-core') == 'Y' &&
          bind.mainGetCommonSync(key: '$_event-available') == 'Y';
    } catch (_) {
      return false;
    }
  }

  static String get scope => bind.mainGetCommonSync(key: '$_event-scope');

  static void _listen() {
    platformFFI.registerEventHandler(_event, _event, (event) async {
      final reply = event['reply'];
      if (reply is! Map<String, dynamic>) return;
      final pending = _pending[event['requestId']];
      Map<String, dynamic> result;
      try {
        result = await gFFI.userModel.publishNativeProfile(reply) ? reply : _stale;
      } catch (_) {
        result = {'result': 'network', 'scope': reply['scope']};
      }
      if (pending != null && !pending.isCompleted) {
        pending.complete(result);
      }
    });
  }

  static Future<Map<String, dynamic>> request(
    String op, {
    required String scope,
    Object? value,
  }) async {
    if (scope.isEmpty || scope != MdNativeProfile.scope) return _stale;
    if (_lastId == 0) _listen();
    final id = ++_lastId;
    final pending = _pending[id] = Completer<Map<String, dynamic>>();
    try {
      await bind.mainSetCommon(
        key: '$_event:$id',
        value: jsonEncode({
          'op': op,
          'scope': scope,
          if (value != null) 'value': value,
        }),
      );
      final reply = await pending.future.timeout(const Duration(minutes: 3));
      if (reply['result'] == 'reset') return reply;
      return reply['scope'] == MdNativeProfile.scope ? reply : _stale;
    } catch (_) {
      return scope == MdNativeProfile.scope ? _network : _stale;
    } finally {
      _pending.remove(id);
    }
  }
}
