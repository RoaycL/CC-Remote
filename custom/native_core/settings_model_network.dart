  bool get nativeNetworkAllowed =>
      !bind.isDisableSettings() && !_hidden(kOptionHideNetworkSetting) && !_pinLocked;

  Future<String> _readProxySummary() async {
    if (!_canReadProxy) return '';
    if (nativeSettingsWindow != null) {
      return bind.mainGetCommon(key: 'md-native-proxy-summary');
    }
    return _formatProxy(await bind.mainGetSocks());
  }

  Future<void> runNativeServerAction(Future<void> Function() run) =>
      _serialize(run);

  Future<String> _nativeNetworkRequest(int window, String id, Object? value) =>
      bind.mainGetCommon(
          key: 'md-native-network-command:${jsonEncode({
            'window': window,
            'id': id,
            'value': value,
          })}');

  Future<String> writeNativeNetwork(int window, String id, Object? value,
      bool Function() active) async {
    var reply = 'failed';
    await _serialize(() async {
      if (!active() || await nativeSettingsRemoteBlocked() || !active() ||
          !nativeNetworkAllowed) {
        return;
      }
      try {
        reply = await _nativeNetworkRequest(window, id, value);
      } finally {
        await _reload();
      }
    });
    return reply;
  }

  Future<void> editNativeProxy(
      BuildContext context, int window, bool Function() active) async {
    if (!active() || await nativeSettingsRemoteBlocked() || !active()) return;
    _requireUnlocked(proxyKey);
    Map<String, dynamic>? stored;
    try {
      final raw = await _nativeNetworkRequest(window, 'proxyRead', null);
      stored = jsonDecode(raw) as Map<String, dynamic>?;
    } catch (_) {
      if (active()) showToast(tr('设置保存失败，请重试。'));
      return;
    }
    if (!active() || !context.mounted) return;
    const ids = ['proxy', 'username', 'password'];

    Future<String> save(String proxy, String username, String password,
        {bool Function()? mayCommit}) async {
      final reply = await writeNativeNetwork(window, 'proxySave',
          {'proxy': proxy, 'username': username, 'password': password},
          mayCommit ?? active);
      if (reply == 'ok') return '';
      if (reply.startsWith('{')) {
        final error = (jsonDecode(reply) as Map)['error'];
        if (error is String) return translate(error);
      }
      return tr('设置保存失败，请重试。');
    }

    if (isMacOS) {
      return _runMacProxyDialog(context,
          [for (final id in ids) stored?[id] as String? ?? ''],
          parentSettings: true, save: save);
    }

    if (isWindows) {
      return showMdWindowsProxy(
        [for (final id in ids) stored?[id] as String? ?? ''],
        active: active,
        maxPasswordLength: bind.mainMaxEncryptLen(),
        save: (proxy, username, password, mayCommit) =>
            save(proxy, username, password, mayCommit: mayCommit),
      );
    }

    await _runDialog(context, () {
      if (active()) {
        changeSocks5Proxy(saveProxy: save, initialSocks: [
          for (final id in ids) stored?[id] as String? ?? '',
        ]);
      }
    });
  }

