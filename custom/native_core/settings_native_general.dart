  static bool? _nativeGeneralOptIn;
  static const _nativeGeneralPrefix = 'nativeGeneral:';

  static final _nativeGeneralHandlers = <String, _Handler>{
    for (final id in const ['dragOverlay', 'wallpaper', 'idlePause'])
      id: (value) => _writeNativeGeneral(id, value),
  };

  static bool _isNativeGeneralAction(String? id) =>
      _open &&
      _tab == MdSettingsTab.general &&
      id != null &&
      id.startsWith(_nativeGeneralPrefix) &&
      _handlers.containsKey(id);

  static void _applyNativeGeneral(_Form form) {
    try {
      if (!(_nativeGeneralOptIn ??=
          bind.mainGetLocalOption(key: 'md-native-core') == 'Y')) {
        return;
      }
      final s = MdSettings.instance;
      final input = jsonEncode({
        'canManageService': s.canManageService,
        'serviceInstalled': s.serviceInstalled,
        'supportsRemoveWallpaper': s.supportsRemoveWallpaper,
        'wakeEnabled': MdWakeAgent.instance.enabled,
        'wakeFooter': mdWakeAgentStatus() ?? mdWakeAgentHint(),
        'language': s.lang,
        'languages': [for (final e in s.langs) [e.key, e.value]],
      });
      final raw = bind.mainGetCommonSync(key: 'md-native-general:$input');
      if (raw.isEmpty) return;
      final groups = _localizeNativeGeneral(raw);
      form.groups
        ..clear()
        ..addAll(groups);
      for (final entry in _nativeGeneralHandlers.entries) {
        if (form.handlers.remove(entry.key) != null) {
          form.handlers['$_nativeGeneralPrefix${entry.key}'] = entry.value;
        }
      }
    } catch (_) {
      _nativeGeneralOptIn = false;
      debugPrint('Native General settings snapshot failed');
    }
  }

  static List<Map<String, Object?>> _localizeNativeGeneral(String raw) {
    final groups = (jsonDecode(raw) as List).cast<Map<String, Object?>>();
    if (groups.isEmpty) throw const FormatException('Empty General settings');
    for (final group in groups) {
      if (group['header'] case final String header) {
        group['header'] = tr(header);
      }
      for (final row in (group['rows'] as List).cast<Map<String, Object?>>()) {
        row['title'] = tr(row['title'] as String);
        if (row['desc'] case final String desc) {
          row['desc'] = row['id'] == 'wakeAgent' ? tr(desc, [mdAppName]) : tr(desc);
        }
        switch (row['id']) {
          case 'closeWindow':
            row['options'] = [
              for (final label in (row['options'] as List).cast<String>())
                tr(label),
            ];
          case 'idlePause':
            row['options'] = [
              for (final minutes in (row['options'] as List).cast<int>())
                minutes == 0 ? tr('从不') : tr('{0} 分钟无操作', [minutes]),
            ];
        }
        if (row['buttons'] case final List buttons) {
          for (final button in buttons.cast<Map<String, Object?>>()) {
            button['label'] = tr(button['label'] as String);
          }
        }
        final id = row['id'];
        if (id is String && _nativeGeneralHandlers.containsKey(id)) {
          row['id'] = '$_nativeGeneralPrefix$id';
        }
      }
    }
    return groups;
  }

  static Future<void> _writeNativeGeneral(String id, Object? value) async {
    final context = _context;
    bool windowActive() =>
        _open &&
        _tab == MdSettingsTab.general &&
        identical(_context, context) &&
        context?.mounted == true;
    try {
      await MdSettings.instance.writeNativeGeneralOption(
          id,
          value,
          () => windowActive() &&
              _isNativeGeneralAction('$_nativeGeneralPrefix$id'));
    } catch (_) {
      if (windowActive()) {
        showToast(tr('设置保存失败，请重试。'));
      }
    } finally {
      if (windowActive()) {
        await _send('settingsUpdate', generalReadback: true);
      }
    }
  }

