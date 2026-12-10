import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'native_profile.dart';

class MdNativeAuth {
  static const _event = 'md-native-auth';
  static final _pending = <int, Completer<Map<String, dynamic>>>{};
  static int _lastId = 0;

  static bool get enabled {
    try {
      return MdNativeProfile.enabled &&
          bind.mainGetCommonSync(key: '$_event-available') == 'Y';
    } catch (_) {
      return false;
    }
  }

  static String get scope => bind.mainGetCommonSync(key: '$_event-scope');

  static int? openForm() =>
      int.tryParse(bind.mainGetCommonSync(key: '$_event-open'));

  static void closeForm(int form) =>
      bind.mainGetCommonSync(key: '$_event-close:$form');

  static int? resetForm(int form) =>
      int.tryParse(bind.mainGetCommonSync(key: '$_event-reset:$form'));

  static void cancelOidc(int form) =>
      bind.mainGetCommonSync(key: '$_event-cancel-oidc:$form');

  static void _listen() {
    platformFFI.registerEventHandler(_event, _event, (event) async {
      final reply = event['reply'];
      if (reply is! Map<String, dynamic>) return;
      final pending = _pending[event['requestId']];
      final account = reply['account'];
      Map<String, dynamic> result = reply;
      if (account is Map<String, dynamic>) {
        try {
          if (!await gFFI.userModel.publishNativeProfile(account) ||
              (account['authScope'] ?? account['scope']) != scope) {
            result = const {'result': 'stale'};
          }
        } catch (_) {
          result = const {'result': 'network'};
        }
      }
      if (pending != null && !pending.isCompleted) pending.complete(result);
    });
  }

  static Future<Map<String, dynamic>> request(
      String scope, Map<String, Object?> operation,
      {int? form}) async {
    if (scope.isEmpty || scope != MdNativeAuth.scope) {
      return const {'result': 'stale'};
    }
    if (_lastId == 0) _listen();
    final id = ++_lastId;
    final pending = _pending[id] = Completer<Map<String, dynamic>>();
    try {
      await bind.mainSetCommon(
        key: '$_event:$id',
        value: jsonEncode({
          'scope': scope,
          if (form != null) 'form': form,
          ...operation,
        }),
      );
      final reply = await pending.future.timeout(const Duration(minutes: 3));
      if (reply['account'] == null && scope != MdNativeAuth.scope) {
        return const {'result': 'stale'};
      }
      return reply;
    } catch (_) {
      return const {'result': 'network'};
    } finally {
      _pending.remove(id);
    }
  }
}
