  int? nativeSettingsWindow;

  bool get nativeSecurityAllowed =>
      !bind.isOutgoingOnly() && !_securitySettingsDisabled;

  static Future<bool> nativeSettingsRemoteBlocked() async {
    if (!await canBeBlocked()) return false;
    final started = DateTime.now().millisecondsSinceEpoch;
    await bind.mainCheckMouseTime();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    return started - await bind.mainGetMouseTime() < 120;
  }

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
      try {
        _nativeGrant({'op': 'close', 'window': window});
      } catch (_) {
        debugPrint('Native Settings authorization could not be closed');
      }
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
    Future<String> verifyGrant(Map<String, Object?> command) =>
        bind.mainGetCommon(key: 'md-native-settings-grant:${jsonEncode({
          ...proof,
          ...command,
        })}');
    if (purpose == 'settings' &&
        await active() &&
        await verifyGrant({'op': 'touchStart'}) == 'ok') {
      final touch = await mdTouchIdVerify(tr('解锁客户端锁定')) == 'ok';
      final verified = touch && await active();
      if (await verifyGrant({'op': 'touchFinish', 'accepted': verified}) ==
          'ok') {
        return true;
      }
    }
    if (!context.mounted || !await active() || !context.mounted) return false;
    Future<bool> verify(String pin) async {
      if (!await active()) return false;
      return await verifyGrant({
        'op': 'pin',
        'purpose': purpose,
        'entered': pin,
      }) == 'ok';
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
      if (!active() || await nativeSettingsRemoteBlocked() || !active()) return;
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
                  active() && !await nativeSettingsRemoteBlocked() && active())) {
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
    if (!active() || !canUseUnlockPin) return;
    final status = _nativePinStatus(window);
    if (status != 'none' && status != 'unlocked') return;
    Future<String> save(String newPin) async =>
        await writeNativeSecurity(window, 'pin', newPin, active)
            ? ''
            : tr('设置保存失败，请重试。');
    await _runDialog(
      context,
      () => changeUnlockPinDialog('', () {}, savePin: save),
      () => mdNativeUnlockPin(savePin: save, hasPin: status == 'unlocked'),
    );
  }

