  List<List<String>> nativeKeyboardActions() => [
        for (final action in _shortcutActions())
          [action.id, translate(action.labelKey)],
      ];

  Future<void> writeNativeKeyboard(
      String id, Map<String, Object?> update, bool Function() active) =>
      _serialize(() async {
        if (!active() || await nativeSettingsRemoteBlocked() || !active()) return;
        _requireUnlocked(id == 'keyboardMode'
            ? kOptionKeyboardMode
            : kShortcutLocalConfigKey);
        try {
          final reply = await bind.mainGetCommon(
              key: 'md-native-keyboard-write:${jsonEncode(update)}');
          if (reply != 'ok') {
            throw StateError('Keyboard setting was not confirmed');
          }
        } finally {
          await _reload();
        }
      });

