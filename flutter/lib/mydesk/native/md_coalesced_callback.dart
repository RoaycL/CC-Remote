import 'dart:async';

/// Runs once on the event queue for all requests made before the callback.
class MdCoalescedCallback {
  MdCoalescedCallback(this._callback);

  final void Function() _callback;
  bool _pending = false;

  void schedule() {
    if (_pending) return;
    _pending = true;
    Timer.run(() {
      _pending = false;
      _callback();
    });
  }
}
