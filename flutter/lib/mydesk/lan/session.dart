import 'package:flutter/foundation.dart';

typedef MyDeskLanReply = Future<void> Function(String value);

class MyDeskLanSession extends ChangeNotifier {
  static const unverifiedEvent = 'mydesk-lan-unverified';

  bool _isLan = false;
  bool _unverified = false;
  final _pending = <String, MyDeskLanReply>{};

  bool get isLan => _isLan;
  bool get unverified => _unverified;
  List<String> get pendingRequests => List.unmodifiable(_pending.keys);

  void connectionReady(String streamType) {
    final unverified = streamType == 'LAN (unverified)';
    final lan = streamType == 'LAN' || unverified;
    if (_isLan == lan && _unverified == unverified) return;
    _isLan = lan;
    _unverified = unverified;
    notifyListeners();
  }

  bool requireConfirmation(String requestId, MyDeskLanReply reply) {
    if (requestId.isEmpty || _pending.containsKey(requestId)) return false;
    _pending[requestId] = reply;
    notifyListeners();
    return true;
  }

  Future<void> decide(String requestId, {required bool allow}) async {
    final reply = _pending[requestId];
    if (reply == null) return;
    await reply('$requestId:${allow ? 'continue' : 'cancel'}');
    if (identical(_pending[requestId], reply)) {
      _pending.remove(requestId);
      notifyListeners();
    }
  }

  void reset() {
    if (!_isLan && _pending.isEmpty) return;
    _isLan = false;
    _unverified = false;
    _pending.clear();
    notifyListeners();
  }
}
