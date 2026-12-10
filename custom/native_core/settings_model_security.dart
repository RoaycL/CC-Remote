  int? nativeSettingsWindow;

  String _nativeGrant(Map<String, Object?> input) =>
      bind.mainGetCommonSync(key: 'md-native-settings-grant:${jsonEncode(input)}');

  void beginNativeSettings() {
    nativeSettingsWindow = int.tryParse(_nativeGrant({'op': 'open'}));
    if (nativeSettingsWindow != null) _unlocked = false;
  }

  void endNativeSettings() {
    final window = nativeSettingsWindow;
    nativeSettingsWindow = null;
    if (window != null) {
      _unlocked = false;
      _nativeGrant({'op': 'close', 'window': window});
    }
  }

  String _nativePinStatus(int window) =>
      _nativeGrant({'op': 'status', 'window': window});

  Future<bool> checkNativeSettingsPin(BuildContext context, int window,
      {required String purpose,
      required bool network,
      required Future<bool> Function() active}) async {
    var accepted = false;
    final proof = <String, Object?>{'window': window, 'network': network};
    if (purpose == 'settings' &&
        await active() &&
        _nativeGrant({...proof, 'op': 'touchStart'}) == 'ok') {
      final touch = await mdTouchIdVerify(tr('解锁客户端锁定')) == 'ok';
      final verified = touch && await active();
      if (_nativeGrant({...proof, 'op': 'touchFinish', 'accepted': verified}) ==
          'ok') {
        return true;
      }
    }
    if (!context.mounted || !await active() || !context.mounted) return false;
    Future<bool> verify(String pin) async {
      if (!await active()) return false;
      final input = jsonEncode({
        ...proof,
        'op': 'pin',
        'purpose': purpose,
        'entered': pin,
      });
      return await bind.mainGetCommon(key: 'md-native-settings-grant:$input') ==
          'ok';
    }

    final native = await _runDialog(
      context,
      () => checkUnlockPinDialog('', () => accepted = true, verifyPin: verify),
      () => mdNativeCheckPin('', verifyPin: verify),
    );
    return native ?? accepted;
  }

  Future<bool> writeNativeSecurity(int window, String id, Object? value,
      bool Function() active) async {
    var confirmed = false;
    await _serialize(() async {
      if (!active() || await mdRemoteBlocked() || !active()) return;
      final input = jsonEncode({'window': window, 'id': id, 'value': value});
      try {
        confirmed = await bind.mainGetCommon(
                key: 'md-native-security-write:$input') ==
            'ok';
        if (id == 'approve' || id == 'verify' || id == 'tempLength') {
          await gFFI.serverModel.updatePasswordModel();
        }
      } finally {
        await _reload();
      }
    });
    return confirmed;
  }

  Future<bool> editNativePermanentCode(BuildContext context, int window,
      bool Function() active) async {
    if (!active() || !context.mounted || !canChangePermanentPassword) return false;
    try {
      if (_pinLocked &&
          !await checkNativeSettingsPin(context, window,
              purpose: 'code',
              network: false,
              active: () async =>
                  active() && !await mdRemoteBlocked() && active())) {
        return false;
      }
      if (!active() || !context.mounted) return false;
      return await _runDialog(
            context,
            () {},
            () => mdEditCustomCode(context,
                save: (code) => writeNativeSecurity(window, 'permanent', code, active)),
          ) ??
          false;
    } finally {
      _nativeGrant({'window': window, 'op': 'clearCode'});
    }
  }

  Future<void> editNativeSettingsPin(BuildContext context, int window,
      bool Function() active) async {
    if (!canUseUnlockPin) return;
    Future<String> save(String newPin) async =>
        await writeNativeSecurity(window, 'pin', newPin, active)
            ? ''
            : tr('设置保存失败，请重试。');
    await _runDialog(
      context,
      () => changeUnlockPinDialog(bind.mainGetUnlockPin(), () {}, savePin: save),
      () => mdNativeUnlockPin(savePin: save),
    );
  }

