  static const _nativeNetworkPrefix = 'nativeNetwork:';
  static const _nativeNetworkFieldOptions = {
    'relay': 'relay-server',
    'relayKey': 'md-relay-key',
    'idServer': 'custom-rendezvous-server',
    'key': 'key',
    'api': 'api-server',
  };
  static int _nativeNetworkRevision = 0;
  static String? _nativeNetworkSnapshot;

  static bool _isNativeNetworkAction(String? id) =>
      _open && _tab == MdSettingsTab.network &&
      id != null && id.startsWith(_nativeNetworkPrefix);

  static bool _applyNativeNetwork(_Form form) {
    final s = MdSettings.instance;
    final window = s.nativeSettingsWindow;
    if (window == null) return false;
    try {
      final srv = MdServerSettings.instance;
      final local = srv.local;
      final tailnet = MdTailnet.instance;
      final summary = [
        if (tailnet.tailnet.isNotEmpty) tailnet.tailnet,
        if (tailnet.ips.isNotEmpty) tr('本机 {0}', [tailnet.ips.first]),
        tr('{0} 台设备在线', [tailnet.peersOnline]),
      ].join(' · ');
      final info = s.ipDirectInfo;
      final input = jsonEncode({
        'window': window,
        'busy': srv.busy,
        'loggedIn': srv.loggedIn,
        'builtIn': srv.usePublicServer,
        'message': srv.message,
        'relayError': srv.relaySyncError,
        'proxySummary': s.proxySummary,
        'fingerprintText': mdIpDirectInfoText(info),
        'fingerprintAvailable': info != null,
        'tailnet': {
          'state': tailnet.state,
          'enabled': tailnet.enabled,
          'busy': tailnet.busy,
          'vaultKey': tailnet.canUseVaultKey,
          'summary': summary,
          'error': tailnet.error,
        },
      });
      final raw = bind.mainGetCommonSync(key: 'md-native-network:$input');
      if (raw.isEmpty) throw const FormatException('Empty Network settings');
      final groups = (jsonDecode(raw) as List).cast<Map<String, Object?>>();
      if (groups.isEmpty) throw const FormatException('Empty Network settings');
      final fields = {
        'relay': local?.relayServer ?? '',
        'relayKey': local?.relayKey ?? '',
        'idServer': local?.idServer ?? '',
        'key': local?.key ?? '',
        'api': mdApiServerFieldText(local?.apiServer ?? ''),
      };
      final locked = groups.first['locked'] == true;
      final revision = 'native:$window:${Object.hashAll(fields.values)}:$locked';
      final key = '$revision:$raw';
      if (_nativeNetworkSnapshot != key) _nativeNetworkRevision++;
      final actionRevision = _nativeNetworkRevision;
      final handlers = <String, _Handler>{};

      void bindAction(Map<String, Object?> row) {
        final id = row['id'] as String;
        final rendered = '$_nativeNetworkPrefix$actionRevision:$id';
        row['id'] = rendered;
        if (row['enabled'] != false) {
          handlers[rendered] = (value) =>
              _runNativeNetwork(window, rendered, id, value);
        }
      }

      void button(Map<String, Object?> row) {
        row['label'] = tr(row['label'] as String);
        bindAction(row);
      }

      for (final group in groups) {
        if (group['header'] case final String text) group['header'] = tr(text);
        if (group['footer'] case final String text) group['footer'] = tr(text);
        if (group['action'] case final Map<String, Object?> action) button(action);
        for (final row in (group['rows'] as List).cast<Map<String, Object?>>()) {
          if (row['t'] == 'field') {
            row['label'] = tr(row['label'] as String);
            row['placeholder'] = tr(row['placeholder'] as String);
            row['value'] = fields[row['id']] ?? '';
            row['rev'] = revision;
            final option = _nativeNetworkFieldOptions[row['id']];
            if (locked || (option != null && bind.mainIsOptionFixed(key: option))) {
              row['enabled'] = false;
            }
            continue;
          }
          row['title'] = tr(row['title'] as String);
          if (row['desc'] case final String text) row['desc'] = tr(text);
          if (row['buttons'] case final List buttons) {
            for (final control in buttons.cast<Map<String, Object?>>()) {
              button(control);
            }
          } else {
            bindAction(row);
          }
        }
      }
      form.groups.addAll(groups);
      form.handlers.addAll(handlers);
      _nativeNetworkSnapshot = key;
      return true;
    } catch (_) {
      _nativeNetworkSnapshot = null;
      s.endNativeSettings();
      debugPrint('Native Network settings snapshot failed');
      return false;
    }
  }

  static Future<void> _runNativeNetwork(
      int window, String action, String id, Object? value) async {
    final context = _context;
    if (context == null || !context.mounted) return;
    final s = MdSettings.instance;
    bool active() =>
        _open && _tab == MdSettingsTab.network && context.mounted &&
        identical(_context, context) && s.nativeSettingsWindow == window;
    Future<bool> allowed() async =>
        active() &&
        !await MdSettings.nativeSettingsRemoteBlocked() &&
        active() &&
        s.nativeNetworkAllowed;
    bool rendered() => active() && _handlers.containsKey(action);
    Future<void> dialog(Future<void> Function(BuildContext) run) =>
        _dialog((c) async {
          if (rendered()) await run(c);
        });
    Future<bool> write(Object? input) async =>
        await s.writeNativeNetwork(window, id, input, rendered) == 'ok';
    Future<void> runServer(Future<void> Function() run) =>
        s.runNativeServerAction(() async {
          if (rendered() && await allowed() && rendered()) await run();
        });

    try {
      if (!await allowed() || !_handlers.containsKey(action)) return;
      final srv = MdServerSettings.instance;
      final t = MdTailnet.instance;
      switch (id) {
        case 'relayGuide':
          await dialog(showMdRelayGuide);
        case 'test':
        case 'save':
          final fields = (value is Map ? value['fields'] : null) as Map?;
          if (fields == null ||
              !const ['relay', 'relayKey', 'idServer', 'key', 'api']
                  .every((key) => fields[key] is String)) {
            return;
          }
          String text(String key) => (fields[key] as String).trim();
          final draft = MdServerConfig(
            idServer: text('idServer'),
            relayServer: text('relay'),
            relayKey: text('relayKey'),
            key: text('key'),
            apiServer: mdApiServerFromField(text('api')),
          );
          if (id == 'test') {
            await runServer(() => srv.test(draft, mayCommit: allowed));
          } else {
            await runServer(() => srv.save(draft, mayCommit: allowed));
          }
        case 'sync':
          await runServer(() => srv.sync(mayCommit: allowed));
        case 'proxy':
          if (Platform.isWindows) {
            if (rendered()) await s.editNativeProxy(context, window, active);
            break;
          }
          if (Platform.isMacOS) {
            if (rendered()) await s.editNativeProxy(context, window, active);
          } else {
            await dialog((c) => s.editNativeProxy(c, window, active));
          }
        case 'copyFingerprint':
          await mdCopyIpDirectFingerprint();
        case 'tailnetOn':
          if (value is! bool) return;
          await t.setEnabled(value, nativeWrite: () async {
            final ok = await write(value);
            if (!ok && active()) showToast(tr('设置保存失败，请重试。'));
            return ok;
          });
        case 'tailnetLogout':
          await dialog((c) => t.logout(c, mayCommit: allowed));
        case 'tailnetVault':
          await dialog((c) => t.loginVault(c, mayCommit: allowed));
        case 'tailnetKey':
          await dialog((c) => t.loginKey(c, mayCommit: allowed));
        case 'tailnetWeb':
        case 'tailnetRetry':
          await dialog((c) => t.loginWeb(c, mayCommit: allowed));
        default:
          final ok = await write(value);
          if (!ok && active()) showToast(tr('设置保存失败，请重试。'));
          if (ok && id == 'ipDirect' && value == true &&
              (s.ipDirectInfo?.port ?? 0) == 0) {
            Future.delayed(const Duration(seconds: 2), s.load);
          }
      }
    } catch (_) {
      if (active()) showToast(tr('设置保存失败，请重试。'));
    } finally {
      if (active()) {
        await _send('settingsUpdate',
            nativeReadback: !(Platform.isWindows && id == 'proxy'));
      }
    }
  }

