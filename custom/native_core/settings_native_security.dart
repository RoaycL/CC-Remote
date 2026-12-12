  static const _nativeSecurityPrefix = 'nativeSecurity:';
  static int _nativeSecurityRevision = 0;
  static String? _nativeSecuritySnapshot;
  static bool _nativeSecurityUnlocking = false;

  static bool _isNativeSecurityAction(String? id) =>
      _open && id != null && id.startsWith(_nativeSecurityPrefix);

  static String _nativeUnlockId(int window) =>
      '${_nativeSecurityPrefix}unlock:$window:${_tab.name}';

  static Future<void> _unlockNativeSettings(int window, MdSettingsTab tab) async {
    if (_nativeSecurityUnlocking) return;
    _nativeSecurityUnlocking = true;
    try {
      await _dialog((context) async {
        final s = MdSettings.instance;
        bool active() =>
            _open && _tab == tab && context.mounted &&
            identical(_context, context) && s.nativeSettingsWindow == window;
        if (!active() ||
            !(tab == MdSettingsTab.security ? s.securityLocked : s.networkLocked)) {
          return;
        }
        if (await s.checkNativeSettingsPin(context, window,
            network: tab == MdSettingsTab.network,
            purpose: 'settings',
            active: () async => active() &&
                !await MdSettings.nativeSettingsRemoteBlocked() && active())) {
          if (active()) await _send('settingsUpdate');
        }
      });
    } catch (_) {
      if (_open) showToast(tr('设置保存失败，请重试。'));
    } finally {
      _nativeSecurityUnlocking = false;
    }
  }

  static bool _applyNativeSecurity(_Form form) {
    final s = MdSettings.instance;
    final window = s.nativeSettingsWindow;
    if (window == null) return false;
    try {
      final vault = MdVault.instance;
      final requests = vault.requests;
      final input = jsonEncode({
        'window': window,
        'supportsPrivacy': s.supportsPrivacyMode,
        'touchAvailable': s.touchIdAvailable,
        'wallpaper': MdWallpapers.instance.shareEnabled,
        'vault': vault.state.name,
        'vaultBusy': vault.busy,
        'vaultRequests': [for (final r in requests) r.deviceName],
      });
      final raw = bind.mainGetCommonSync(key: 'md-native-security:$input');
      if (raw.isEmpty) throw const FormatException('Empty Security settings');
      final snapshot = jsonDecode(raw) as Map<String, dynamic>;
      final groups = (snapshot['groups'] as List).cast<Map<String, Object?>>();
      if (groups.isEmpty) throw const FormatException('Empty Security settings');
      final snapshotKey = jsonEncode([raw, [for (final r in requests) r.id]]);
      if (_nativeSecuritySnapshot != snapshotKey) _nativeSecurityRevision++;
      final revision = _nativeSecurityRevision;
      final handlers = <String, _Handler>{};

      void bindAction(Map<String, Object?> control) {
        final id = control['id'] as String;
        final action = '$_nativeSecurityPrefix$revision:$id';
        control['id'] = action;
        if (control['enabled'] != false) {
          handlers[action] = (value) async {
            if (control['t'] == 'select' && value == control['index']) return;
            await _runNativeSecurity(window, action, id, value, requests);
          };
        }
      }

      for (final group in groups) {
        if (group['header'] case final String title) group['header'] = tr(title);
        if (group['footer'] case final String text) group['footer'] = tr(text);
        for (final row in (group['rows'] as List).cast<Map<String, Object?>>()) {
          row['title'] = tr(row['title'] as String,
              (row.remove('titleArgs') as List?)?.cast<String>() ?? const []);
          if (row['desc'] case final String desc) {
            row['desc'] = tr(desc,
                (row.remove('descArgs') as List?)?.cast<String>() ?? const []);
          }
          if (row['options'] case final List options) {
            row['options'] = [
              for (final option in options.cast<String>())
                row['id'] == 'tempLength' ? tr('{0} 位', [option]) : tr(option),
            ];
          }
          if (row['buttons'] case final List buttons) {
            for (final button in buttons.cast<Map<String, Object?>>()) {
              button['label'] = tr(button['label'] as String);
              bindAction(button);
            }
          } else {
            bindAction(row);
          }
        }
      }
      form.groups.addAll(groups);
      form.handlers.addAll(handlers);
      _nativeSecuritySnapshot = snapshotKey;
      return true;
    } catch (_) {
      _nativeSecuritySnapshot = null;
      s.endNativeSettings();
      debugPrint('Native Security settings snapshot failed');
      return false;
    }
  }

  static Future<void> _runNativeSecurity(int window, String action, String id,
      Object? value, List<MdVaultRequest> requests) async {
    final context = _context;
    if (context == null || !context.mounted || _tab != MdSettingsTab.security) return;
    final s = MdSettings.instance;
    bool active() =>
        _open && _tab == MdSettingsTab.security && context.mounted &&
        identical(_context, context) && s.nativeSettingsWindow == window;
    Future<bool> allowed() async =>
        active() && !await MdSettings.nativeSettingsRemoteBlocked() && active() &&
        s.nativeSecurityAllowed;
    Future<bool> unlocked() async => await allowed() && !s.securityLocked;
    bool rendered() => active() && _handlers.containsKey(action);
    Future<void> dialog(Future<void> Function(BuildContext) run,
        {bool keepSettingsFocus = false}) =>
        _dialog((c) async {
          if (rendered()) await run(c);
        }, keepSettingsFocus: keepSettingsFocus);
    Future<bool> write(Object? input) async =>
        s.writeNativeSecurity(window, id, input, rendered);
    try {
      if (!await allowed() || !_handlers.containsKey(action)) return;
      if (id != 'permanent' && s.securityLocked) return;
      final v = MdVault.instance;
      switch (id) {
        case 'permanent':
          await dialog((c) async {
            await s.editNativePermanentCode(c, window, active);
          });
        case 'pin':
          await dialog((c) => s.editNativeSettingsPin(c, window, active));
        case 'whitelist':
          await dialog((c) => s.editWhitelist(c, nativeSave: (entries) async {
            if (!await s.writeNativeSecurity(window, id, entries, active) && active()) {
              showToast(tr('设置保存失败，请重试。'));
            }
          }));
        case 'touchId':
          if (value is! bool) return;
          final reason = tr(value ? '启用触控ID以保护密码信息' : '关闭触控ID校验功能');
          if (await mdTouchIdVerify(reason) == 'ok' && !await write(value) && active()) {
            showToast(tr('设置保存失败，请重试。'));
          }
        case 'wallpaper':
          if (value is bool) await MdWallpapers.instance.setShareEnabled(value);
        case 'vaultCreate':
          await dialog((c) => v.create(c, mayCommit: unlocked));
        case 'vaultJoin':
          await dialog((c) => v.join(c, mayCommit: unlocked,
              active: () => active() && !s.securityLocked));
        case 'vaultUnlock':
          await dialog((c) => v.unlock(c, mayCommit: unlocked,
              onAlternative: (action) => dialog((c) async {
            if (!await unlocked()) return;
            if (action == 'join') {
              await v.join(c, mayCommit: unlocked,
                  active: () => active() && !s.securityLocked);
            } else if (action == 'forgot') {
              await v.reset(c, mayCommit: unlocked);
            }
          })), keepSettingsFocus: true);
        case 'vaultReset':
          await dialog((c) => v.reset(c, mayCommit: unlocked));
        case 'vaultChange':
          await dialog((c) => v.changePassphrase(c, mayCommit: unlocked));
        case 'vaultLock':
          await v.lock();
        case _ when id.startsWith('vaultRequest:'):
          final index = int.parse(id.substring('vaultRequest:'.length));
          final request = requests[index];
          if (!v.requests.contains(request)) return;
          await dialog((c) => v.review(c, request, mayCommit: unlocked));
        default:
          if (id == 'verify' && value == 2 &&
              await bind.mainGetCommon(key: 'permanent-password-set') != 'true') {
            var saved = false;
            await dialog((c) async {
              if (await unlocked() && c.mounted) {
                saved = await s.editNativePermanentCode(c, window, active);
              }
            });
            if (!saved) return;
            if (!await s.writeNativeSecurity(window, id, value, active) && active()) {
              showToast(tr('设置保存失败，请重试。'));
            }
            return;
          }
          if (!await write(value) && active()) {
            showToast(tr('设置保存失败，请重试。'));
          }
      }
    } catch (_) {
      if (active()) showToast(tr('设置保存失败，请重试。'));
    } finally {
      if (active()) await _send('settingsUpdate', nativeReadback: true);
    }
  }

