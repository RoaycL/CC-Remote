part of 'settings.dart';

class _KeyboardTab extends StatefulWidget {
  const _KeyboardTab();

  @override
  State<_KeyboardTab> createState() => _KeyboardTabState();
}

class _KeyboardTabState extends State<_KeyboardTab> {
  bool _busy = false;
  String? _error;
  late final _capabilities = ShortcutModel.currentPlatformCapabilities();
  late final _groups = filterKeyboardShortcutActionGroupsForPlatform(
    _capabilities,
  );
  late final _labels = {
    for (final entry in allActionEntries(kKeyboardShortcutActionGroups))
      entry.id: entry.labelKey,
  };

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      debugPrint(
        'MyDesk keyboard settings operation failed: ${error.runtimeType}',
      );
      if (mounted) _error = '快捷键设置保存失败，请重试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Map<String, dynamic> _readConfig() {
    final raw = bind.mainGetLocalOption(key: kShortcutLocalConfigKey);
    if (raw.isNotEmpty) {
      try {
        return jsonDecode(raw) as Map<String, dynamic>;
      } catch (error) {
        debugPrint(
          'Invalid keyboard shortcut configuration: ${error.runtimeType}',
        );
      }
    }
    return {};
  }

  Future<void> _writeBindings(
    Map<String, dynamic> config,
    List<Map<String, dynamic>> bindings,
  ) async {
    config['bindings'] = bindings;
    await bind.mainSetLocalOption(
      key: kShortcutLocalConfigKey,
      value: jsonEncode(config),
    );
    bind.mainReloadKeyboardShortcuts();
  }

  Future<void> _edit(KeyboardShortcutActionEntry entry) async {
    final config = _readConfig();
    final result = await showRecordingDialog(
      context: context,
      actionId: entry.id,
      actionLabel: translate(entry.labelKey),
      existingBindings: shortcutBindingMapsFrom(config['bindings']),
      actionLabelLookup: (id) => translate(_labels[id] ?? id),
    );
    if (result == null || !mounted) return;
    final latest = _readConfig();
    final bindings = shortcutBindingMapsFrom(latest['bindings'])
      ..removeWhere(
        (item) =>
            item['action'] == entry.id ||
            item['action'] == result.clearActionId,
      )
      ..add(result.binding);
    await _writeBindings(latest, bindings);
  }

  Future<void> _clear(String action) async {
    final config = _readConfig();
    final bindings = shortcutBindingMapsFrom(config['bindings'])
      ..removeWhere((item) => item['action'] == action);
    await _writeBindings(config, bindings);
  }

  Future<void> _reset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('还原默认按键'),
        content: const Text('将所有功能快捷键恢复为默认设置。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialog).pop(true),
            child: const Text('还原'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _writeBindings(
      _readConfig(),
      filterDefaultBindingsForPlatform(
        jsonDecode(bind.mainGetDefaultKeyboardShortcuts()) as List,
        _capabilities,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = ShortcutModel.isEnabled();
    final canEdit = !_busy && !isOptionFixed(kShortcutLocalConfigKey);
    final before = bind.mainGetUserDefaultOption(key: kOptionKeyboardMode);
    const modes = {
      kKeyMapMode: '映射模式',
      kKeyTranslateMode: '翻译模式',
      kKeyLegacyMode: '传统模式',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error case final error?) Text(error, style: MdText.body),
        _SettingsGroup(
          title: '快捷键行为',
          rows: [
            _SettingsRow(
              label: '启用远控快捷键',
              description: '匹配的按键组合由控制端处理。',
              control: _SettingsSwitch(
                value: enabled,
                onChanged: canEdit
                    ? (value) => _run(() => ShortcutModel.setEnabled(value))
                    : null,
              ),
            ),
            if (enabled)
              _SettingsRow(
                label: '将按键传给远端',
                description: '透传期间暂停匹配本地功能快捷键。',
                control: _SettingsSwitch(
                  value: ShortcutModel.isPassThrough(),
                  onChanged: canEdit
                      ? (value) =>
                          _run(() => ShortcutModel.setPassThrough(value))
                      : null,
                ),
              ),
          ],
        ),
        _SettingsGroup(
          title: '功能快捷键',
          description: '在远控时触发本地功能。选择「编辑」录制新的组合键。',
          rows: [
            if (!enabled)
              const Padding(
                padding: EdgeInsets.all(13),
                child: Text('启用远控快捷键后即可编辑。', style: MdText.caption),
              ),
            if (enabled) ...[
              for (final group in _groups) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(13, 9, 13, 5),
                  child: Text(translate(group.titleKey), style: MdText.caption),
                ),
                for (final entry in allActionEntries([group]))
                  _entry(entry, canEdit),
              ],
              Padding(
                padding: const EdgeInsets.all(9),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _SettingsButton(
                    '还原默认按键',
                    canEdit ? () => _run(_reset) : null,
                  ),
                ),
              ),
            ],
          ],
        ),
        _SettingsGroup(
          title: '远控按键映射',
          rows: [
            _SettingsRow(
              label: '默认键盘模式',
              description: '控制远端设备时使用的默认按键处理方式。',
              control: _SettingsChoice(
                value: modes.containsKey(before) ? before : kKeyMapMode,
                choices: modes,
                onSelected: _busy || isOptionFixed(kOptionKeyboardMode)
                    ? null
                    : (mode) => _run(
                          () => bind.mainSetUserDefaultOption(
                            key: kOptionKeyboardMode,
                            value: mode,
                          ),
                        ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _entry(KeyboardShortcutActionEntry entry, bool canEdit) {
    final label = translate(entry.labelKey);
    final combo = ShortcutDisplay.formatFor(entry.id, requireEnabled: false);
    return _SettingsRow(
      label: label,
      control: Wrap(
        spacing: 4,
        runSpacing: 4,
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (combo != null)
            for (final key in combo.split('+')) _Keycap(key),
          _SettingsButton(
            '编辑',
            canEdit ? () => _run(() => _edit(entry)) : null,
            tooltip: '编辑 $label',
          ),
          if (combo != null)
            IconButton(
              tooltip: '清除 $label',
              icon: const Icon(Icons.close, size: 15),
              constraints: const BoxConstraints.tightFor(width: 27, height: 29),
              padding: EdgeInsets.zero,
              onPressed: canEdit ? () => _run(() => _clear(entry.id)) : null,
            ),
        ],
      ),
    );
  }
}

class _Keycap extends StatelessWidget {
  const _Keycap(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    final text = mac
        ? const {
              'Cmd': '⌘',
              'Control': '⌃',
              'Option': '⌥',
              'Shift': '⇧',
              'Enter': '↩',
            }[label] ??
            label
        : label;
    return Semantics(
      label: label,
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: MdColors.accentSoft,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          child: Text(
            text,
            style: MdText.caption.copyWith(color: MdColors.accent),
          ),
        ),
      ),
    );
  }
}
