import 'package:flutter/foundation.dart';

import '../../common.dart' show SessionID;
import '../../models/platform_model.dart' show bind;

const mdAutoUnlockOption = 'mydesk-auto-unlock';
const mdAutoUnlockEvent = 'mydesk_auto_unlock';
const _osPasswordOption = 'os-password';
const _hasOsPassword = 'mydesk-has-saved-os-password';

enum MdAutoUnlockState {
  unknown,
  unlocked,
  locked,
  unlocking,
  failed,
  needsPassword,
}

bool mdAutoUnlockEnabled() =>
    !kIsWeb && bind.mainGetLocalOption(key: mdAutoUnlockOption) != 'N';

Future<void> mdSetAutoUnlockEnabled(bool enabled) async {
  if (kIsWeb) return;
  await bind.mainSetLocalOption(
    key: mdAutoUnlockOption,
    value: enabled ? 'Y' : 'N',
  );
}

bool mdHasSavedOsPassword(String peerId) =>
    !kIsWeb &&
    bind.mainGetPeerOptionSync(id: peerId, key: _hasOsPassword) == 'Y';

/// An empty password clears the local credential. A storage error throws.
Future<void> mdSetOsPassword(String peerId, String pw) async {
  if (kIsWeb) throw UnsupportedError('OS passwords require the native client');
  if (!bind.mainSetPeerOptionSync(
    id: peerId,
    key: _osPasswordOption,
    value: pw,
  )) {
    throw StateError('Could not update the saved OS password');
  }
}

/// A native remote-control session owns this notifier through [sessionId].
class MdAutoUnlock extends ChangeNotifier {
  MdAutoUnlock({required this.sessionId, required this.peerId});

  final SessionID sessionId;
  final String peerId;
  MdAutoUnlockState _nativeState = MdAutoUnlockState.unknown;

  bool get hasSavedPassword => mdHasSavedOsPassword(peerId);

  MdAutoUnlockState get state {
    if ((_nativeState == MdAutoUnlockState.locked ||
            _nativeState == MdAutoUnlockState.failed) &&
        !hasSavedPassword) {
      return MdAutoUnlockState.needsPassword;
    }
    return _nativeState;
  }

  Future<void> savePassword(String pw) async {
    await mdSetOsPassword(peerId, pw);
    if (hasListeners) notifyListeners();
  }

  Future<void> clearPassword() => savePassword('');

  /// Queues an attempt. Observe [state] for the outcome.
  Future<void> unlockNow() async {
    if (kIsWeb) return;
    await bind.sessionSetFlutterOption(
      sessionId: sessionId,
      k: mdAutoUnlockEvent,
      v: 'unlock',
    );
  }

  /// Called by the native session event listener.
  void acceptNativeState(String? state) {
    final next =
        MdAutoUnlockState.values.asNameMap()[state] ??
        MdAutoUnlockState.unknown;
    if (next == _nativeState) return;
    _nativeState = next;
    notifyListeners();
  }
}
