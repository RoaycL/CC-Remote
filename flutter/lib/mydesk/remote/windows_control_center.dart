part of 'control_center_menu.dart';

Future<bool> showMdWindowsControlCenter(
  BuildContext context,
  FFI ffi,
  MyDeskSessionState session, {
  required bool Function() current,
  required Future<({bool available, int? value})> Function(Map<String, Object?>)
      present,
  required MdRemotePanelPresenter pick,
  required Future<void> Function(VoidCallback) confirmLock,
  required bool Function() canSendClipboard,
}) async {
  final menu = _SessionMenu(context, ffi, session);
  final center =
      _WindowsControlCenter(menu, current, pick, confirmLock, canSendClipboard);
  final initial = await center.load();
  if (!current()) return true;
  final response = await present(initial);
  if (!current()) return true;
  if (!response.available || response.value == 0) return false;
  final action = center.keys[response.value];
  if (action == null) return true;
  await center.load();
  if (current()) await center.actions[action]?.call();
  return true;
}

class _WindowsControlCenter {
  _WindowsControlCenter(this.menu, this.current, this.pick, this.confirmLock,
      this.canSendClipboard);

  final _SessionMenu menu;
  final bool Function() current;
  final MdRemotePanelPresenter pick;
  final Future<void> Function(VoidCallback) confirmLock;
  final bool Function() canSendClipboard;
  final keys = <int, String>{};
  final actions = <String, FutureOr<void> Function()>{};

  FFI get ffi => menu.ffi;
  FfiModel get model => menu.model;
  bool get _input => model.keyboard && !model.viewOnly;

  Map<String, Object?> _choice(
    String key,
    String label,
    FutureOr<void> Function()? run, {
    String type = 'button',
    String? hint,
    String? subtitle,
    bool on = false,
  }) {
    final id = keys.length + 1;
    if (run != null) {
      keys[id] = key;
      actions[key] = run;
    }
    return {
      'id': run == null ? -1 : id,
      't': type,
      'label': label,
      'enabled': run != null,
      if (hint != null) 'hint': hint,
      if (subtitle != null) 'subtitle': subtitle,
      'checked': on,
    };
  }

  Map<String, Object?> _switch(
          String key, String label, bool value, FutureOr<void> Function()? run,
          {String? subtitle}) =>
      _choice('$key:$value', label, run,
          type: 'toggle', on: value, subtitle: subtitle);

  static List<_Item> _items(List<_Node> nodes) => [
        for (final node in nodes)
          if (node is _Item)
            node
          else if (node is _Sub)
            ..._items(node.children),
      ];

  Future<void> _pick(String title, List<_Item> Function() load) async {
    final entries = load();
    if (entries.isEmpty) return;
    final callbacks = <VoidCallback>[];
    final items = _native(entries, callbacks);
    final result = await pick({
      'layout': 'controlChoices',
      'title': title,
      'items': items,
    });
    if (!current() || result == null || result < 0) return;
    final index = items.indexWhere((item) => item['id'] == result);
    if (index < 0) return;
    final chosen = entries[index];
    final live = load()
        .where((item) =>
            item.label == chosen.label &&
            item.hint == chosen.hint &&
            item.checked == chosen.checked)
        .singleOrNull;
    live?.onPressed?.call();
  }

  Future<Map<String, Object?>> load() async {
    keys.clear();
    actions.clear();
    final (views, toggles, keyboard) = await (
      toolbarViewStyle(menu.context, menu.id, ffi),
      toolbarDisplayToggle(menu.context, menu.id, ffi),
      bind.sessionGetKeyboardMode(sessionId: menu.sid),
    ).wait;
    if (!current()) return {};
    final controls = toolbarControls(menu.context, menu.id, ffi);
    final enabled = _input;
    final pi = menu.pi;
    final displayIndex = pi.currentDisplay;
    final display = pi.tryGetDisplayIfNotAllDisplay();
    final connection = ConnectionTypeState.find(menu.id);
    final direct = connection.direct.value == ConnectionType.strDirect;
    final relayed = connection.isValid() && !direct;
    final secure = connection.secure.value == ConnectionType.strSecure;
    final privacy = PrivacyModeState.find(menu.id).value;
    final block = BlockInputState.find(menu.id).value;
    final mic = mdMicOn(ffi);
    final floating = myDeskHideFloatingBall.value;
    final peripherals = menu._peripherals(keyboard, null);
    final keyboardModes = peripherals
        .whereType<_Sub>()
        .where((item) => item.icon == Icons.keyboard_outlined)
        .firstOrNull;
    final mouseModes = peripherals
        .whereType<_Sub>()
        .where((item) => item.icon == Icons.mouse_outlined)
        .firstOrNull;

    VoidCallback? control(String action) => menu._control(controls, action);
    TToggleMenu? toggle(String action) =>
        toggles.where((item) => item.actionId == action).firstOrNull;
    Map<String, Object?> fromToggle(String action, String label,
        {bool invert = false}) {
      final item = toggle(action);
      final value = item != null && (invert ? !item.value : item.value);
      return _switch(
          action,
          label,
          value,
          item?.onChanged == null
              ? null
              : () => item!.onChanged?.call(!item.value));
    }

    List<_Item> resolutions() {
      final live = menu.pi.tryGetDisplayIfNotAllDisplay();
      if (!_input || live == null || menu.pi.currentDisplay != displayIndex) {
        return [];
      }
      return _items(menu._resolutions(displayIndex, live));
    }

    final resolutionsAtOpen = resolutions();
    List<TToggleMenu> privacyMenus() {
      final state = PrivacyModeState.find(menu.id);
      if ((!menu.pi.features.privacyMode || !model.keyboard) &&
          state.value.isEmpty) return [];
      return toolbarPrivacyMode(state, menu.context, menu.id, ffi);
    }

    final privacyAtOpen = privacyMenus();
    FutureOr<void> Function()? privacyAction() {
      if (!enabled || privacyAtOpen.isEmpty) return null;
      final active = privacyAtOpen.where((item) => item.value).firstOrNull;
      if (active != null || privacyAtOpen.length == 1) {
        final item = active ?? privacyAtOpen.single;
        return item.onChanged == null
            ? null
            : () => item.onChanged?.call(!item.value);
      }
      return () => _pick(tr('被控端防窥模式'), () {
            if (!_input || PrivacyModeState.find(menu.id).value.isNotEmpty) {
              return [];
            }
            return [
              for (final item in privacyMenus())
                _toggle(_menuLabel(item.child, tr('防窥模式')), item),
            ];
          });
    }

    Map<String, Object?> segments(
            String label, List<Map<String, Object?>> options,
            {String? subtitle}) =>
        {
          't': 'segments',
          'label': label,
          'children': options,
          'subtitle': subtitle
        };
    Map<String, Object?> group(String title, List<Map<String, Object?>> rows) =>
        {'title': title, 'items': rows};
    List<Map<String, Object?>> modeChoices(String key, _Sub? section) => [
          for (final (index, item) in _items(section?.children ?? []).indexed)
            _choice(
                '$key:${item.label}',
                key == 'mouse'
                    ? tr(index == 0 ? '使用主控端鼠标' : '使用被控端鼠标')
                    : item.label,
                item.checked == true ? null : item.onPressed,
                on: item.checked == true),
        ];
    final lock = control(kShortcutActionInsertLock);
    final virtual = menu._virtualScreens().whereType<_Item>().firstOrNull;
    final scale = [
      for (final item in views)
        if (item.value == kRemoteViewStyleAdaptive ||
            item.value == kRemoteViewStyleOriginal)
          _choice(
              'scale:${item.value}',
              item.value == kRemoteViewStyleAdaptive ? tr('自适应') : '1:1',
              item.value == item.groupValue || item.onChanged == null
                  ? null
                  : () => item.onChanged?.call(item.value),
              on: item.value == item.groupValue),
    ];
    return {
      'layout': 'controlCenter',
      'title': tr('控制中心'),
      'subtitle': [
        myDeskDeviceName(menu.id, ffi),
        if (display != null)
          tr('显示屏 {0}', [displayIndex + 1])
        else if (displayIndex == kAllDisplayValue)
          translate('All monitors'),
      ].join(' · '),
      'overflow': [
        {'t': 'item', 'id': 0, 'label': tr('更多'), 'enabled': true}
      ],
      'groups': [
        group(tr('显示屏'), [
          // Preserve choice IDs when both scale options are available.
          segments(tr('缩放'), scale.reversed.toList()),
          _choice(
              'resolution:$displayIndex',
              translate('Resolution'),
              resolutionsAtOpen.any((item) => item.onPressed != null)
                  ? () => _pick(translate('Resolution'), resolutions)
                  : null,
              hint: resolutionsAtOpen
                      .where((item) => item.checked == true)
                      .firstOrNull
                      ?.label ??
                  (display == null
                      ? '—'
                      : '${(display.width / display.scale).round()}×${(display.height / display.scale).round()}')),
          _choice('virtual:$privacy', tr('创建虚拟屏幕'), virtual?.onPressed,
              hint: tr('创建')),
        ]),
        group(tr('声音'), [
          fromToggle(kShortcutActionToggleMute, tr('播放被控端声音'), invert: true),
          _switch(
              'mic',
              tr('开启麦克风'),
              mic,
              enabled && !model.isPeerAndroid
                  ? () => mdSetMic(ffi, !mic)
                  : null),
        ]),
        group(tr('外设'), [
          segments(tr('键盘模式'), modeChoices('keyboard', keyboardModes)),
          segments(tr('鼠标模式'), modeChoices('mouse', mouseModes),
              subtitle: translate('Relative mouse mode')),
        ]),
        group(tr('安全'), [
          _switch('privacy:$privacy', tr('被控端防窥模式'), privacy.isNotEmpty,
              privacyAction(),
              subtitle: privacy.isNotEmpty
                  ? tr('被控端屏幕已防护，遮挡屏幕内容')
                  : tr('被控端屏幕未防护，旁人可见')),
          _switch('block', tr('屏蔽被控端输入'), block,
              enabled ? control(kShortcutActionToggleBlockInput) : null),
          fromToggle(
              kShortcutActionToggleLockAfterSessionEnd, tr('远程结束后，被控端自动锁屏')),
          _choice('lock', tr('锁定被控端'),
              enabled && lock != null ? () => confirmLock(lock) : null,
              hint: tr('锁定')),
        ]),
        group(tr('工具'), [
          _choice('sas', tr('发送 Ctrl+Alt+Del'),
              control(kShortcutActionSendCtrlAltDel),
              hint: translate('Send')),
          _choice('refresh', tr('刷新画面'), control(kShortcutActionRefresh),
              hint: translate('Refresh')),
          _choice(
              'clipboard',
              tr('发送剪贴板内容为按键'),
              canSendClipboard()
                  ? control(kShortcutActionSendClipboardKeystrokes)
                  : null,
              hint: translate('Send')),
          _switch(
              'relay',
              tr('使用安全中转连接'),
              relayed && secure,
              direct
                  ? () => model.reconnect(ffi.dialogManager, menu.sid, true,
                      persistRelay: false)
                  : null,
              subtitle: tr('画面卡顿时，可提升流畅度，仅本次远控生效。')),
        ]),
        group(tr('窗口'), [
          fromToggle(kShortcutActionToggleQualityMonitor, tr('显示网络状态')),
          _switch('floating', tr('全屏状态隐藏悬浮球'), floating,
              () => setMyDeskHideFloatingBall(!floating)),
        ]),
      ],
    };
  }
}
