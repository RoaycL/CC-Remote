import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart'
    show mainGetPeerBoolOptionSync, translate, versionCmp;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart'
    show
        kPeerOptionAllowWaylandKeyboard,
        shouldShowWaylandKeyboardPrompt,
        showWaylandKeyboardInputWarningDialog,
        showVirtualDisplayMenu;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../i18n/i18n.dart';
import '../remote/control_center_menu.dart' show showMdTitleBarControlCenter;
import '../remote/microphone.dart' show mdMicOn;
import '../remote/security_panel.dart' show MdSessionSecurity;
import '../remote/session_state.dart';

typedef _Node = Map<String, Object?>;

Future<void> showMdMacFullscreenQuality(
  FFI ffi,
  bool Function() current,
  Future<int?> Function(Map<String, Object?> state,
          {Map<String, Object?> Function()? metrics})
      present,
) async {
  const fpsOption = 'custom-fps';
  // The MyDesk release overlay raises the session cap to 144 fps.
  const rates = [30, 60, 90, 144];
  int? validSavedFps(String? option) {
    final fps = int.tryParse(option ?? '');
    return fps != null && fps >= kMinFps && fps <= rates.last ? fps : null;
  }

  final sid = ffi.sessionId;
  final (quality, custom, savedFps, publicServer) = await (
    bind.sessionGetImageQuality(sessionId: sid),
    bind.sessionGetCustomImageQuality(sessionId: sid),
    bind.sessionGetOption(sessionId: sid, arg: fpsOption),
    bind.mainIsUsingPublicServer(),
  ).wait;
  if (!current() || quality == null) return;

  final unrestricted = !publicServer || ffi.ffiModel.direct == true;
  final version = ffi.ffiModel.pi.version;
  final canSetFps = unrestricted && versionCmp(version, '1.2.0') >= 0;
  final maxQuality = unrestricted && versionCmp(version, '1.2.2') >= 0
      ? kMaxMoreQuality
      : kMaxQuality;
  final fps =
      (canSetFps ? validSavedFps(savedFps) : null) ?? kDefaultFps.toInt();
  // The encoder multiplies the 5 Mbps 4K base by quality / 50.
  final presets = <(String, String, int?)>[
    (tr('自动'), _text('随网络', '隨網路', 'Adaptive'), null),
    (_text('流畅', '流暢', 'Smooth'), '2M', 20),
    (_text('标准', '標準', 'Standard'), '5M', 50),
    (tr('高清'), '10M', 100),
    (tr('超清'), '20M', 200),
    (tr('原画'), '50M', 500),
  ];
  final fpsLabel = tr('帧率');
  final qualityLimit = _text(
    '此画质需要 1.2.2 或更新的对端及直连或私有服务器',
    '此畫質需要 1.2.2 或更新的對端及直連或私人伺服器',
    'Requires a 1.2.2+ peer and a direct or private-server connection',
  );

  String? fpsLimit;
  if (!unrestricted) {
    fpsLimit = _text(
      '公共中继限为 30 帧/秒',
      '公共中繼限為 30 幀/秒',
      'Public relay is limited to 30 fps',
    );
  } else if (!canSetFps) {
    fpsLimit = _text('被控端不支持自定义帧率', '被控端不支援自訂幀率',
        'Remote device does not support custom frame rates');
  }

  _Node frameRateItem(int index, int rate) {
    return {
      't': 'item',
      'id': presets.length + index,
      'label': '$rate',
      'enabled': canSetFps,
      'checked': fps == rate,
      if (fpsLimit != null) 'hint': fpsLimit,
    };
  }

  _Node metrics() {
    final data = ffi.qualityMonitorModel.data;
    final delay = int.tryParse(data.delay ?? '');
    final codec = data.codecFormat;
    final direct = ffi.ffiModel.direct;
    return {
      'metrics': [
        {
          'label': _text('延迟', '延遲', 'Latency'),
          'value': delay == null || delay < 0 ? '—' : tr('{0} ms', [delay]),
        },
        {'label': fpsLabel, 'value': data.fps ?? '—'},
        {'label': tr('丢包'), 'value': data.packetLoss ?? '—'},
      ],
      'summary': [
        if (direct != null) tr(direct ? '直连' : '中继'),
        if (codec != null && codec.isNotEmpty) codec,
      ].join(' · '),
    };
  }

  final picked = await present({
    'layout': 'quality',
    'title': tr('画质'),
    'items': [
      {
        't': 'sub',
        'label': tr('画质'),
        'subtitle': _text(
          '码率跟着画质走，选「自动」时按网速调整',
          '位元率隨畫質變化，選「自動」時按網速調整',
          'Bitrate follows quality. Auto adapts to the connection.',
        ),
        'hint': _text(
          '标注为 4K 参考码率，实际码率随会话变化。',
          '標示為 4K 參考位元率，實際位元率隨連線變化。',
          'Labels show 4K reference bitrates. Actual bitrate varies by session.',
        ),
        'children': [
          for (final (id, (label, subtitle, ratio)) in presets.indexed)
            {
              't': 'item',
              'id': id,
              'label': label,
              'subtitle': subtitle,
              'enabled': ratio == null || ratio <= maxQuality,
              'checked': ratio == null
                  ? quality == kRemoteImageQualityBalanced
                  : quality == kRemoteImageQualityCustom &&
                      custom?.firstOrNull == ratio,
              if (ratio != null && ratio > maxQuality) 'hint': qualityLimit,
            },
        ],
      },
      {
        't': 'sub',
        'label': fpsLabel,
        if (!rates.contains(fps))
          'hint': _text('当前 $fps 帧/秒', '目前 $fps 幀/秒', 'Current: $fps fps'),
        'children': [
          for (final (index, rate) in rates.indexed) frameRateItem(index, rate),
        ],
      },
    ],
    ...metrics(),
  }, metrics: metrics);
  if (!current() || picked == null || picked < 0) return;
  if (picked >= presets.length) {
    final index = picked - presets.length;
    if (canSetFps && index < rates.length) {
      await bind.sessionSetCustomFps(sessionId: sid, fps: rates[index]);
    }
    return;
  }

  final (_, _, ratio) = presets[picked];
  if (ratio != null) {
    if (ratio > maxQuality) return;
    await bind.sessionSetCustomImageQuality(sessionId: sid, value: ratio);
  }
  final restoreFps = ratio == null && canSetFps
      ? validSavedFps(
          await bind.sessionGetOption(sessionId: sid, arg: fpsOption))
      : fps;
  if (!current()) return;
  await bind.sessionSetImageQuality(
    sessionId: sid,
    value:
        ratio == null ? kRemoteImageQualityBalanced : kRemoteImageQualityCustom,
  );
  // The quality setter resets FPS for non-custom quality.
  if (restoreFps != null && restoreFps != kDefaultFps && current()) {
    await bind.sessionSetCustomFps(sessionId: sid, fps: restoreFps);
  }
}

/// Presents the existing menu's real action IDs in the macOS control center.
/// Returning false lets the caller present its existing fullscreen More menu.
Future<bool> showMdMacControlCenter(
  BuildContext context,
  FFI ffi,
  MyDeskSessionState session, {
  required bool fullscreen,
  required bool Function() current,
  required bool Function() consentCurrent,
  required bool Function() canSendClipboard,
  required Future<({bool available, int? value})> Function(Map<String, Object?>)
      present,
  required Future<int?> Function(List<Map<String, Object?>>) presentMenu,
  required FutureOr<void> Function() onExit,
  required Future<void> Function(VoidCallback) confirmLock,
}) async {
  var handled = true;
  await showMdTitleBarControlCenter(
    context,
    ffi,
    session,
    current: current,
    onExit: onExit,
    confirmLock: confirmLock,
    present: (items) async {
      final controls = _ControlCenter(ffi, items, canSendClipboard);
      final result = await present(controls.snapshot());
      if (!current()) return null;
      final choice = result.value;
      if (!result.available || choice == controls.overflow) {
        handled = !fullscreen;
        return fullscreen ? null : presentMenu(items);
      }
      if (choice == null || !controls.canRun(choice)) return null;
      if (choice == controls.clipboard) {
        await _sendClipboard(ffi, current, consentCurrent, canSendClipboard);
        return null;
      }
      return choice;
    },
  );
  return handled;
}

List<_Node> _nodes(Object? value) =>
    (value as List?)?.whereType<_Node>().toList() ?? [];

_Node? _find(List<_Node> nodes, String source) {
  final label = tr(source);
  return nodes.where((node) => node['label'] == label).firstOrNull;
}

List<_Node> _children(List<_Node> nodes, String source) =>
    _nodes(_find(nodes, source)?['children']);

Iterable<int> _actionIds(List<_Node> nodes) sync* {
  for (final node in nodes) {
    final id = node['id'];
    if (id is int && id >= 0 && node['enabled'] == true) yield id;
    yield* _actionIds(_nodes(node['children']));
  }
}

String _text(String cn, String tw, String en) => switch (MdI18n.current) {
      MdLang.zhCN => cn,
      MdLang.zhTW => tw,
      MdLang.en => en,
    };

String mdMacDisplayTitle(int number) =>
    _text('显示器 $number', '顯示器 $number', 'Display $number');

const _lockAfter = 'lock-after-session-end';
const _network = 'show-quality-monitor';
const _mute = 'disable-audio';

class _ControlCenter {
  _ControlCenter(this.ffi, this.items, this.canSendClipboard)
      : overflow =
            _actionIds(items).fold(-1, (max, id) => id > max ? id : max) + 1;

  final FFI ffi;
  final List<_Node> items;
  final bool Function() canSendClipboard;
  final int overflow;
  int? clipboard;
  final _actions = <int, bool Function()>{};

  bool canRun(int id) => _actions[id]?.call() == true;

  bool get _input => ffi.ffiModel.keyboard && !ffi.ffiModel.viewOnly;

  bool _option(String key) =>
      bind.sessionGetToggleOptionSync(sessionId: ffi.sessionId, arg: key);

  _Node? _control(
    _Node? node, {
    String type = 'button',
    String? label,
    String? hint,
    String? subtitle,
    required bool Function() allowed,
  }) {
    if (node == null) return null;
    _register([node], allowed);
    return {
      ...node,
      't': type,
      'enabled': node['enabled'] == true && allowed(),
      if (label != null) 'label': label,
      if (hint != null) 'hint': hint,
      if (subtitle != null) 'subtitle': subtitle,
    };
  }

  _Node? _choices(
    String label,
    List<_Node> options, {
    String? value,
    String? subtitle,
    required bool Function() allowed,
  }) {
    if (options.isEmpty) return null;
    _register(options, allowed);
    return {
      't': value == null ? 'segments' : 'menu',
      'label': label,
      if (value != null) 'hint': value,
      if (subtitle != null) 'subtitle': subtitle,
      'children': allowed() ? options : _disabled(options),
    };
  }

  List<_Node> _disabled(List<_Node> options) => [
        for (final option in options)
          {
            ...option,
            'enabled': false,
            if (option['children'] != null)
              'children': _disabled(_nodes(option['children'])),
          },
      ];

  void _register(List<_Node> nodes, bool Function() allowed) {
    for (final id in _actionIds(nodes)) {
      _actions[id] = allowed;
    }
  }

  _Node _group(String id, String name, List<_Node?> rows) =>
      {'id': id, 'title': tr(name), 'items': rows.nonNulls.toList()};

  _Node snapshot() {
    final model = ffi.ffiModel;
    final pi = model.pi;
    final peripherals = _children(items, '外设');
    final security = _children(items, '安全');
    final tools = _children(items, '工具');
    final more = _children(items, '更多');
    final audio = _find(_children(items, '声音'), '播放被控端声音');
    final microphone = _find(peripherals, '开启麦克风');
    final block = _find(tools, '屏蔽被控端输入');
    final lock = _find(security, '远程结束后，被控端自动锁屏');
    final privacy = _find(security, '被控端防窥模式');
    final network = _find(more, '显示网络状态');
    final floating = _find(more, '全屏状态隐藏悬浮球');
    final clip = _find(tools, '发送剪贴板内容为按键');
    clipboard = clip?['id'] as int?;
    final privacyAtOpen = PrivacyModeState.find(ffi.id).value;
    final displayAtOpen = pi.currentDisplay;
    final display = pi.tryGetDisplayIfNotAllDisplay();
    final displayName = displayAtOpen >= 0 && displayAtOpen < pi.displays.length
        ? mdMacDisplayTitle(displayAtOpen + 1)
        : displayAtOpen == kAllDisplayValue
            ? translate('All monitors')
            : null;
    final displayChildren = _children(items, '显示屏');
    final resolutions = [
      for (final node in displayChildren)
        if (node['t'] != 'sep' && node['label'] != tr('缩放')) node,
    ];
    final currentResolution = resolutions
            .where((node) => node['checked'] == true)
            .firstOrNull?['label'] as String? ??
        (display == null
            ? '-'
            : '${(display.width / display.scale).round()}×${(display.height / display.scale).round()}');
    final zoom = [
      for (final option in _children(items, '窗口'))
        if (option['label'] == tr('实际大小 1:1'))
          {...option, 'label': '1:1'}
        else
          option,
    ];
    final scaleOptions = _children(displayChildren, '缩放');
    final customZoom = _children(scaleOptions, '自定义缩放');
    List<_Node> shortLabels(String row, Map<String, String> labels) => [
          for (final node in _children(peripherals, row))
            {...node, 'label': labels[node['label']] ?? node['label']},
        ];
    final keyboard = shortLabels('键盘模式', {
      tr('映射模式'): _text('映射', '對映', 'Map'),
      tr('翻译模式'): _text('翻译', '翻譯', 'Translate'),
      tr('兼容模式'): _text('传统', '傳統', 'Legacy'),
    });
    final mouse = shortLabels('鼠标模式', {
      tr('使用主控端鼠标'): _text('主控端', '主控端', 'Local'),
      tr('使用被控端鼠标'): _text('被控端', '被控端', 'Remote'),
    });

    bool input() => _input;
    bool privacyAllowed() =>
        _input &&
        PrivacyModeState.find(ffi.id).value == privacyAtOpen &&
        (model.permissions['privacy_mode'] != false ||
            privacyAtOpen.isNotEmpty);
    bool virtualDisplay() =>
        _input &&
        showVirtualDisplayMenu(ffi) &&
        PrivacyModeState.find(ffi.id).value.isEmpty;
    bool unchanged(_Node? toggle, bool actual) =>
        (toggle?['checked'] == true) == actual;

    final privacyOptions = _nodes(privacy?['children']);
    final privacyChooser = _choices(
      tr('被控端防窥模式'),
      privacyOptions,
      value: _protectionValue(privacyAtOpen.isNotEmpty),
      allowed: privacyAllowed,
    );
    for (final choice in privacyOptions) {
      _register(
        [choice],
        () =>
            privacyAllowed() &&
            (choice['checked'] == true ||
                model.permissions['privacy_mode'] != false),
      );
    }

    return {
      'layout': 'controlCenter',
      'title': tr('控制中心'),
      'context': [
        myDeskDeviceName(ffi.id, ffi),
        if (displayName != null) displayName,
      ].join(' · '),
      'overflow': {
        't': 'item',
        'id': overflow,
        'enabled': true,
        'label': tr('更多'),
      },
      'left': [
        _group('display', '显示屏', [
          _choices(tr('缩放'), zoom, allowed: () => true),
          if (zoom.every((item) => item['checked'] != true))
            _choices(
              tr('自定义缩放'),
              customZoom,
              value: customZoom
                      .where((node) => node['checked'] == true)
                      .firstOrNull?['label'] as String? ??
                  tr('自定义缩放'),
              allowed: () => true,
            ),
          _choices(
            tr('分辨率'),
            resolutions,
            value: currentResolution,
            allowed: () => _input && model.pi.currentDisplay == displayAtOpen,
          ),
          if (resolutions.isEmpty && display != null)
            {'t': 'value', 'label': tr('分辨率'), 'hint': currentResolution},
          _control(
            _find(items, '创建虚拟屏幕'),
            label: _text('虚拟屏幕', '虛擬螢幕', 'Virtual display'),
            hint: tr('创建'),
            subtitle: _text('被控端没接显示器时也能用', '被控端沒接顯示器時也能用',
                'Use when the remote device has no display'),
            allowed: virtualDisplay,
          ),
          _control(_find(items, '切换下一个屏幕'),
              hint: translate('Next'),
              allowed: () => myDeskCanSwitchDisplay(ffi)),
        ]),
        _group('audio', '声音', [
          _control(
            audio,
            type: 'toggle',
            allowed: () =>
                model.permissions['audio'] != false &&
                unchanged(audio, !_option(_mute)),
          ),
          _control(
            microphone,
            type: 'toggle',
            subtitle: _text('把你的声音传到被控端', '把你的聲音傳到被控端',
                'Send your voice to the remote device'),
            allowed: () =>
                _input &&
                !model.isPeerAndroid &&
                unchanged(microphone, mdMicOn(ffi)),
          ),
        ]),
        _group('peripherals', '外设', [
          _choices(tr('键盘模式'), keyboard, allowed: input),
          _choices(tr('鼠标模式'), mouse,
              subtitle: _text('被控端鼠标适合玩游戏', '被控端滑鼠適合玩遊戲',
                  'Remote mouse works well for games'),
              allowed: input),
        ]),
      ],
      'right': [
        _group('security', '安全', [
          privacyChooser ??
              _control(
                privacy,
                type: 'toggle',
                subtitle: privacyAtOpen.isEmpty
                    ? _text('被控端熄屏，旁人看不到', '被控端熄屏，旁人看不到',
                        'Blanks the remote display for privacy')
                    : tr('被控端屏幕已防护，遮挡屏幕内容'),
                allowed: privacyAllowed,
              ),
          _control(
            block,
            type: 'toggle',
            allowed: () =>
                _input &&
                model.permissions['block_input'] != false &&
                unchanged(block, BlockInputState.find(ffi.id).value),
          ),
          _control(
            lock,
            label: _lockAfterLabel(),
            type: 'toggle',
            allowed: () => _input && unchanged(lock, _option(_lockAfter)),
          ),
          _control(_find(security, '锁定被控端'),
              hint: tr('锁定'), allowed: input),
        ]),
        _group('tools', '工具', [
          _control(
            _find(peripherals, '发送 Ctrl+Alt+Del'),
            hint: tr('发送'),
            allowed: () => _input && (model.isPeerLinux || model.pi.sasEnabled),
          ),
          _control(_find(tools, '刷新画面'), hint: tr('刷新'), allowed: () => true),
          _control(clip,
              label: _text('剪贴板内容作为按键发送', '將剪貼簿內容當作按鍵傳送',
                  'Send clipboard as keystrokes'),
              hint: tr('发送'),
              allowed: canSendClipboard),
          _control(
            _find(_children(items, '画质'), '使用安全中转连接'),
            type: 'relayAction',
            subtitle: _text('画面卡顿时可试试，只对这次生效', '畫面卡頓時可試試，只對這次生效',
                'Try if the picture stutters. Applies to this session only.'),
            allowed: () =>
                ConnectionTypeState.find(ffi.id).direct.value ==
                ConnectionType.strDirect,
          ),
        ]),
        _group('window', '窗口', [
          _control(network,
              type: 'toggle',
              allowed: () => unchanged(network, _option(_network))),
          _control(
            floating,
            type: 'toggle',
            label: _text(
                '全屏时隐藏悬浮球', '全螢幕時隱藏懸浮球', 'Hide floating ball in full screen'),
            allowed: () => unchanged(floating, myDeskHideFloatingBall.value),
          ),
        ]),
      ],
    };
  }
}

Future<void> _sendClipboard(
  FFI ffi,
  bool Function() current,
  bool Function() consentCurrent,
  bool Function() canSendClipboard,
) async {
  bool allowed(bool Function() active) => active() && canSendClipboard();
  Future<void> send(bool Function() active) async {
    if (!allowed(active)) return;
    final value = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (value != null && allowed(active)) {
      await bind.sessionInputString(sessionId: ffi.sessionId, value: value);
    }
  }

  if (!allowed(current)) return;
  final pi = ffi.ffiModel.pi;
  final session = ffi.sessionId.toString();
  if (shouldShowWaylandKeyboardPrompt(
    connectionId: session,
    isWaylandPeer: pi.platform == kPeerPlatformLinux && pi.isWayland,
    allowWaylandKeyboardRemembered:
        mainGetPeerBoolOptionSync(ffi.id, kPeerOptionAllowWaylandKeyboard),
  )) {
    ffi.inputModel.keyboardInputAllowed = false;
    showWaylandKeyboardInputWarningDialog(
      id: ffi.id,
      connectionId: session,
      ffi: ffi,
      onEnable: () => send(consentCurrent),
    );
  } else {
    await send(current);
  }
}

String _lockAfterLabel() =>
    _text('结束后自动锁屏', '結束後自動鎖定', 'Lock remote when the session ends');

String _protectionValue(bool? on) => on == null ? '-' : tr(on ? '已开启' : '未开启');

List<_Node> _securityRows(FFI ffi, MdSessionSecurity security) {
  final model = ffi.ffiModel;
  final privacyActive = PrivacyModeState.find(ffi.id).value.isNotEmpty;
  final privacy = privacyActive
      ? true
      : model.pi.features.privacyMode
          ? false
          : null;
  final lockAfter = ffi.connType == ConnType.defaultConn && !model.isPeerAndroid
      ? bind.sessionGetToggleOptionSync(
          sessionId: ffi.sessionId, arg: _lockAfter)
      : null;
  final encrypted = security.valid ? security.trusted : null;
  return [
    {
      'id': 'encryption',
      'label': tr('加密连接'),
      'on': encrypted,
      'value': encrypted == true
          ? tr('已防护')
          : encrypted == false
              ? security.summary
              : '-',
    },
    {
      'id': 'privacy',
      'label': _text('被控端防窥', '被控端防窺', 'Remote privacy'),
      'on': privacy,
      'value': _protectionValue(privacy),
    },
    {
      'id': 'lockAfter',
      'label': _lockAfterLabel(),
      'on': lockAfter,
      'value': _protectionValue(lockAfter),
    },
  ];
}

Map<String, Object?> mdMacConnectionInfoState(
    FFI ffi, Map<String, Object?> state) {
  final security = MdSessionSecurity(ffi.id);
  final values =
      _nodes(state['items']).where((row) => row['t'] == 'value').toList();
  final metricValues = {
    for (final row in values.skip(3)) row['label']: row['hint']
  };
  final primaryDetails = [
    '帧率',
    '丢包率',
    '卡顿',
    '带宽占用',
    '编解码器',
    '建立用时',
  ];
  return {
    ...state,
    'layout': 'connectionInfo',
    'title': security.valid
        ? (security.trusted ? tr('连接已加密') : security.summary)
        : tr('网络延时'),
    'transport': security.valid ? metricValues[tr('连接方式')] : '-',
    'trusted': security.valid ? security.trusted : null,
    'latency': [
      for (final (index, row) in values.take(3).indexed)
        if (index == 0)
          {...row, 'label': _text('当前延迟', '目前延遲', 'Current latency')}
        else
          row,
    ],
    'details': [
      for (final name in primaryDetails)
        {
          't': 'value',
          'label': tr(name),
          'hint': metricValues[tr(name)] ?? '-',
        },
    ],
    'securityTitle': tr('安全状态'),
    'security': _securityRows(ffi, security),
    'fingerprintLabel': tr('对方身份指纹'),
    'fingerprint': security.fingerprint,
  };
}

String mdMacConnectionInfoCopyText(FFI ffi, String text) {
  final security = MdSessionSecurity(ffi.id);
  return [
    text,
    for (final row in _securityRows(ffi, security).skip(1))
      '${row['label']}: ${row['value']}',
    '${tr('对方身份指纹')}: ${security.fingerprint.isEmpty ? '-' : security.fingerprint}',
  ].join('\n');
}
