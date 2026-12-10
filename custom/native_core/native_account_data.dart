import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'native_profile.dart';

class MdNativeAccountData {
  static const _event = 'md-native-account-data';
  static const _stale = {'result': 'stale'};
  static const _unavailable = {'result': 'unavailable'};
  static final _pending = <int, Completer<Map<String, dynamic>>>{};
  static int _lastId = 0;
  static bool? _available;

  static bool get enabled =>
      MdNativeProfile.enabled && (_available ??= _readAvailable());

  static bool _readAvailable() {
    try {
      return bind.mainGetCommonSync(key: '$_event-available') == 'Y';
    } catch (_) {
      return false;
    }
  }

  static String get scope => MdNativeProfile.scope;

  static bool isCurrent(String origin) => origin.isNotEmpty && scope == origin;

  static bool hasAccount(String username) {
    try {
      final cache = jsonDecode(bind.mainGetLocalOption(key: 'user_info'));
      return cache is Map && cache['name'] == username;
    } catch (_) {
      return false;
    }
  }

  static void _listen() {
    platformFFI.registerEventHandler(_event, _event, (event) async {
      final reply = event['reply'];
      if (reply is! Map<String, dynamic>) return;
      final pending = _pending[event['requestId']];
      try {
        if (reply['result'] == 'reset') {
          await gFFI.userModel.publishNativeProfile({
            'result': 'reset',
            'resetOther': true,
          });
        }
      } catch (_) {
        // A new sign-in may replace the models during the reset.
      } finally {
        if (pending != null && !pending.isCompleted) pending.complete(reply);
      }
    });
  }

  static Future<Map<String, dynamic>> request(
    String op,
    String origin, [
    Object? value,
  ]) async {
    if (!isCurrent(origin)) return _stale;
    if (_lastId == 0) _listen();
    final id = ++_lastId;
    final pending = _pending[id] = Completer<Map<String, dynamic>>();
    try {
      await bind.mainSetCommon(
        key: '$_event:$id',
        value: jsonEncode({
          'op': op,
          'scope': origin,
          if (value != null) 'value': value,
        }),
      );
      final reply = await pending.future.timeout(const Duration(minutes: 3));
      return isCurrent(origin) && reply['scope'] == origin ? reply : _stale;
    } catch (_) {
      return isCurrent(origin) ? _unavailable : _stale;
    } finally {
      _pending.remove(id);
    }
  }
}
