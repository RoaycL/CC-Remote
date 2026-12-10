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

    Future<String> save(String proxy, String username, String password) async {
      final reply = await writeNativeNetwork(window, 'proxySave',
          {'proxy': proxy, 'username': username, 'password': password}, active);
      if (reply == 'ok') return '';
      if (reply.startsWith('{')) {
        final error = (jsonDecode(reply) as Map)['error'];
        if (error is String) return translate(error);
      }
      return tr('设置保存失败，请重试。');
    }

    await _runDialog(
      context,
      () {
        if (active()) {
          changeSocks5Proxy(saveProxy: save, initialSocks: [
            for (final id in ids) stored?[id] as String? ?? '',
          ]);
        }
      },
      () async {
        var busy = false;
        var submitted = false;
        String? error;
        final shown = await MdSheet.show(
          waitForEventOnClose: true,
          build: () => {
            'parent': 'settings',
            'title': translate('Socks5/Http(s) Proxy'),
            'width': 500,
            'groups': [
              {
                'footer': translate('default_proxy_tip'),
                'rows': [
                  for (final (i, id) in ids.indexed)
                    {
                      't': 'field',
                      'id': id,
                      'label': translate(const ['Server', 'Username', 'Password'][i]),
                      'value': stored?[id] as String? ?? '',
                      'rev': '0',
                      if (id == 'password') ...{
                        'secure': true,
                        'maxLength': bind.mainMaxEncryptLen(),
                      },
                    },
                ],
              },
            ],
            'busy': busy,
            if (error != null) 'error': error,
            'buttons': [
              {'id': 'cancel', 'label': tr('取消'), 'cancel': true, 'enabled': !busy},
              {'id': 'save', 'label': tr('保存'), 'primary': true, 'enabled': !busy},
            ],
          },
          onEvent: (sheet, id, value) async {
            if (id == 'cancel') return sheet.close();
            if (id != 'save' || busy || !active()) return;
            final fields = [for (final field in ids) mdSheetField(value, field)];
            busy = true;
            submitted = true;
            error = null;
            sheet.refresh();
            try {
              final result = await save(fields[0], fields[1], fields[2]);
              if (result.isEmpty) return sheet.close();
              error = result;
            } catch (_) {
              error = tr('设置保存失败，请重试。');
            } finally {
              busy = false;
              sheet.refresh();
            }
          },
        );
        return shown || submitted ? true : null;
      },
    );
  }

