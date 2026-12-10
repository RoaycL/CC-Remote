  static bool? _nativeGeneralOptIn;

  static final _nativeGeneralHandlers = <String, _Handler>{
    for (final id in const ['dragOverlay', 'wallpaper', 'idlePause'])
      id: (value) => _writeNativeGeneral(id, value),
  };

  static bool _isNativeGeneralAction(String? id) =>
      _open &&
      _tab == MdSettingsTab.general &&
      _nativeGeneralHandlers.containsKey(id) &&
      identical(_handlers[id], _nativeGeneralHandlers[id]);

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
        'languages': [for (final e in s.langs) [e.key, e.value]],
      });
      final raw = bind.mainGetCommonSync(key: 'md-native-general:$input');
      if (raw.isEmpty) return;
      final groups = _localizeNativeGeneral(raw);
      form.groups
        ..clear()
        ..addAll(groups);
      for (final entry in _nativeGeneralHandlers.entries) {
        if (form.handlers.containsKey(entry.key)) {
          form.handlers[entry.key] = entry.value;
        }
      }
    } catch (error) {
      _nativeGeneralOptIn = false;
      debugPrint('Native General settings snapshot failed: $error');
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
      }
    }
    return groups;
  }

  static Future<void> _writeNativeGeneral(String id, Object? value) async {
    try {
      await MdSettings.instance.writeNativeGeneralOption(
          id,
          value,
          () => _isNativeGeneralAction(id) && _context?.mounted == true);
    } catch (error) {
      debugPrint('Native General settings write failed: $error');
      if (_isNativeGeneralAction(id)) {
        unawaited(_send('settingsUpdate', generalReadback: true));
      }
    }
  }

