  static const _nativeKeyboardPrefix = 'nativeKeyboard:';
  static int _nativeKeyboardRevision = 0;
  static String? _nativeKeyboardSnapshot;

  static void _applyNativeKeyboard(_Form form) {
    try {
      if (!(_nativeGeneralOptIn ??=
          bind.mainGetLocalOption(key: 'md-native-core') == 'Y')) {
        return;
      }
      final s = MdSettings.instance;
      final actions = s.nativeKeyboardActions();
      final raw = bind.mainGetCommonSync(
          key: 'md-native-keyboard:${jsonEncode({'actions': actions})}');
      if (raw.isEmpty) {
        _nativeKeyboardSnapshot = null;
        return;
      }
      final snapshot = jsonDecode(raw) as Map<String, dynamic>;
      final stamp = snapshot['stamp'] as String;
      final groups = (snapshot['groups'] as List).cast<Map<String, Object?>>();
      if (_nativeKeyboardSnapshot != raw) _nativeKeyboardRevision++;
      final revision = _nativeKeyboardRevision;
      final handlers = <String, _Handler>{};

      void bindAction(Map<String, Object?> control) {
        final id = control['id'] as String;
        final action = '$_nativeKeyboardPrefix$revision:$id';
        control['id'] = action;
        handlers[action] = (value) =>
            _runNativeKeyboard(action, id, value, stamp, actions);
      }

      void button(Map<String, Object?> control) {
        control['label'] = tr(control['label'] as String);
        bindAction(control);
      }

      for (final group in groups) {
        group['header'] = tr(group['header'] as String);
        if (group['footer'] case final String footer) {
          group['footer'] = tr(footer);
        }
        if (group['action'] case final Map<String, Object?> action) {
          button(action);
        }
        for (final row in (group['rows'] as List).cast<Map<String, Object?>>()) {
          final title = row['title'] as String;
          if (row['buttons'] case final List buttons) {
            final number = row.remove('number');
            final functional = buttons.isNotEmpty &&
                (buttons.first['id'] as String).startsWith('key:');
            for (final control in buttons.cast<Map<String, Object?>>()) {
              button(control);
            }
            row['title'] = functional
                ? title
                : tr(title, number == null ? const [] : ['$number']);
            row['empty'] = tr(row['empty'] as String);
          } else {
            row['title'] = tr(title);
            bindAction(row);
          }
          if (row['desc'] case final String desc) row['desc'] = tr(desc);
          if (row['options'] case final List options) {
            row['options'] = [for (final label in options.cast<String>()) tr(label)];
          }
        }
      }
      if (groups.isEmpty) throw const FormatException('Empty Keyboard settings');
      form.groups
        ..clear()
        ..addAll(groups);
      form.handlers
        ..removeWhere((id, _) => id != '_unlock')
        ..addAll(handlers);
      _nativeKeyboardSnapshot = raw;
    } catch (_) {
      _nativeKeyboardSnapshot = null;
      debugPrint('Native Keyboard settings snapshot failed');
    }
  }

  static bool _isNativeKeyboardAction(String? id) =>
      _open &&
      _tab == MdSettingsTab.keyboard &&
      id != null &&
      id.startsWith(_nativeKeyboardPrefix) &&
      _handlers.containsKey(id);

  static Future<void> _runNativeKeyboard(String action, String id, Object? value,
      String stamp, List<List<String>> actions) async {
    final context = _context;
    if (context == null || !context.mounted) return;
    bool active() =>
        identical(_context, context) &&
        context.mounted &&
        _isNativeKeyboardAction(action);
    final s = MdSettings.instance;

    Future<void> write(Map<String, Object?> update) =>
        s.writeNativeKeyboard(
            id, {'stamp': stamp, 'actions': actions, ...update}, active);

    try {
      if (id.startsWith('key:') ||
          id.startsWith('localKey:') ||
          id == 'addLocalShortcut' ||
          id == 'addLocalShortcutRow') {
        if (!active() || await MdSettings.nativeSettingsRemoteBlocked() || !active()) return;
        await _dialog((c) async {
          if (!active()) return;
          final index = id.startsWith('localKey:')
              ? int.parse(id.substring('localKey:'.length))
              : null;
          if (id.startsWith('key:')) {
            final key = id.substring('key:'.length);
            await s.editShortcut(c, key,
                nativeSave: (result) => write({
                      'op': 'edit',
                      'id': key,
                      'chord': result.binding,
                      'replace': result.clearActionId,
                    }));
          } else {
            await s.editLocalShortcut(c, index,
                (result) => write({
                      'op': 'editLocal',
                      'index': index,
                      'chord': result.binding,
                      'replace': result.clearActionId,
                    }));
          }
        });
      } else {
        await write(switch (id) {
          'shortcuts' => {'op': 'toggle', 'enabled': value},
          'keyboardMode' => {'op': 'mode', 'index': value},
          'resetShortcuts' => {'op': 'reset'},
          _ => {'op': 'deleteLocal', 'index': int.parse(id.substring('localDel:'.length))},
        });
      }
    } catch (_) {
      if (active()) showToast(tr('设置保存失败，请重试。'));
    } finally {
      if (_open && _tab == MdSettingsTab.keyboard && identical(_context, context)) {
        await _send('settingsUpdate', nativeReadback: true);
      }
    }
  }

