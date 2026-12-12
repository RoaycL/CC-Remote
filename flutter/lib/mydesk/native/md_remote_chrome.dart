import 'dart:async';
import 'dart:convert' show jsonEncode;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/remote_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import 'md_macos_session_dialog.dart';
import '../i18n/i18n.dart';
import '../remote/auto_unlock_ui.dart';
import '../remote/connection_info.dart';
import '../remote/control_center_menu.dart';
import '../remote/exit_confirm_dialog.dart';
import '../remote/session_state.dart';
import '../remote/session_title_bar.dart' show MyDeskSessionControls;
import 'md_macos_session_panels.dart';
import 'md_native.dart';
import 'md_remote_panels.dart';
import 'md_windows_remote_quality.dart';
import '../remote/game_mouse.dart';

class MdRemoteChrome {
  static const _channel = MethodChannel('mydesk/remote_chrome');
  static final canvasFocused = ValueNotifier(false);
  static Future<void> Function(MethodCall)? _action;
  static Future<void> Function(Map)? _security;

  static SessionID newSessionId() => Uuid().v4obj();

  static bool get requested =>
      mdNativeAvailable &&
      bind.mainGetLocalOption(key: 'md-native-remote-chrome') != 'N';

  static Future<void> attach() async {
    MdRemotePanels.enabled = false;
    mdNativeSessionSheets = false;
    if (isWindows && (!mdNativeAvailable || kUseCompatibleUiMode)) {
      return;
    }
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'canvasFocus':
          canvasFocused.value = call.arguments == true;
        case 'action':
          await _action?.call(call);
        case 'securityAction':
          final args = call.arguments;
          if (args is Map) await _security?.call(args);
        default:
          throw MissingPluginException(call.method);
      }
    });
    final panels = MdRemotePanels.requested;
    try {
      stateGlobal.nativeRemoteChrome = await mdNativeChannel.invokeMethod<bool>(
            'remoteChromeAttach',
            {'height': kDesktopRemoteTabBarHeight, 'panels': panels},
          ) ==
          true;
    } on MissingPluginException {
      // The runner can use the existing Flutter chrome without the channel.
    } catch (error) {
      debugPrint('Native remote chrome attach: $error');
    }
    MdRemotePanels.enabled = stateGlobal.nativeRemoteChrome && panels;
    if (!stateGlobal.nativeRemoteChrome) {
      _channel.setMethodCallHandler(null);
    } else if (isWindows && panels) {
      // Windows negotiates panels after attach; macOS decides at attach.
      MdRemotePanels.enabled = await _send<bool>('enablePanels') == true;
      mdNativeSessionSheets = MdRemotePanels.enabled;
      if (MdRemotePanels.enabled) await mdNativeProbeCapabilities();
    }
  }

  static Future<void> restoreCanvas() => _send<void>('canvas');

  static Future<({bool available, int? value})> _sendPanel(
      Map<String, Object?> args, {String method = 'panel'}) async {
    try {
      return (
        available: true,
        value: await _channel.invokeMethod<int>(method, args),
      );
    } on PlatformException catch (error) {
      if (error.code == 'blocked') return (available: true, value: null);
      debugPrint('Native remote chrome $method: $error');
      return (available: false, value: null);
    } on MissingPluginException {
      return (available: false, value: null);
    }
  }

  static Future<T?> _send<T>(String method,
      [Object? args, VoidCallback? onFailure]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (error) {
      debugPrint('Native remote chrome $method: $error');
      onFailure?.call();
      return null;
    } on MissingPluginException {
      onFailure?.call();
      return null;
    }
  }
}

// Windows reports the outer frame and the Flutter child in physical pixels.
// The child already excludes the native title bar and non-client borders.
Rect? mdAdaptiveRemoteFrame(Rect frame, Size viewport, Size display) {
  if (viewport.isEmpty ||
      display.isEmpty ||
      viewport.width > frame.width ||
      viewport.height > frame.height) {
    return null;
  }
  final image = applyBoxFit(BoxFit.contain, display, viewport).destination;
  final dx = (viewport.width - image.width).round();
  final dy = (viewport.height - image.height).round();
  if ((dx <= 1 && dy <= 1) ||
      frame.width - dx < 300 ||
      frame.height - dy < 300) {
    return null;
  }
  return Rect.fromLTWH(frame.left + dx ~/ 2, frame.top + dy ~/ 2,
      frame.width - dx, frame.height - dy);
}

class MdRemoteChromeHost extends StatefulWidget {
  const MdRemoteChromeHost({
    super.key,
    required this.controller,
    required this.windowId,
    required this.child,
  });

  final DesktopTabController controller;
  final int windowId;
  final Widget child;

  @override
  State<MdRemoteChromeHost> createState() => _MdRemoteChromeHostState();
}

class _MdRemoteChromeHostState extends State<MdRemoteChromeHost> {
  DesktopTabState get _state => widget.controller.state.value;
  TabInfo? get _selected {
    final state = _state;
    return state.selected >= 0 && state.selected < state.tabs.length
        ? state.tabs[state.selected]
        : null;
  }
  FFI? _watched;
  VoidCallback? _detachUnlock;
  String? _nativeSnapshot;
  bool _hideMacFloatingBall = false;

  Future<void> _fitConnectedWindow(FFI ffi) async {
    final style = ffi.canvasModel.viewStyle;
    if (style.style != kRemoteViewStyleAdaptive ||
        style.displayWidth <= 0 ||
        style.displayHeight <= 0) return;
    final window = WindowController.fromWindowId(widget.windowId);
    try {
      if (await window.isMaximized() || await window.isMinimized()) return;
      final frame = await window.getFrame();
      if (!mounted ||
          !identical(_watched, ffi) ||
          ffi.closed ||
          stateGlobal.fullscreen.value ||
          _state.tabs.length != 1 ||
          ffi.canvasModel.viewStyle != style) return;
      final target = mdAdaptiveRemoteFrame(frame, View.of(context).physicalSize,
          Size(style.displayWidth.toDouble(), style.displayHeight.toDouble()));
      if (target != null) await window.setFrame(target);
    } on PlatformException catch (error) {
      debugPrint('Fit remote window: $error');
    }
  }

  @override
  void initState() {
    super.initState();
    MdRemoteChrome._action = _handle;
  }

  @override
  void dispose() {
    MdRemoteChrome._action = null;
    _detachUnlock?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (isMacOS)
            Positioned.fill(
              child: MyDeskSessionControls(
                controller: widget.controller,
                floating: true,
                hiddenByNativeDock: _hideMacFloatingBall,
              ),
            ),
          Obx(() {
            final rows = [
              for (final tab in _state.tabs)
                _tabRow(tab, tab.page as RemotePage)
            ];
            final page = _selected?.page as RemotePage?;
            final ffi = page == null ? null : _session(page).connected.value;
            final relative = page != null &&
                stateGlobal.relativeMouseModeState[page.id] == true;
            final fullscreen =
                (isWindows || isMacOS) && stateGlobal.fullscreen.value;
            final dockEnabled = fullscreen && MdRemotePanels.enabled;
            final hideWindowsBall =
                isWindows && dockEnabled && myDeskHideFloatingBall.value;
            // AppKit can enter fullscreen before Dart's fullscreen state updates.
            final hideNativeDock = isMacOS && MdRemotePanels.enabled
                ? myDeskHideFloatingBall.value
                : null;
            final ready = ffi != null &&
                !ffi.closed &&
                ffi.ffiModel.waitForFirstImage.isFalse;
            void publish() {
              final data = ready ? ffi.qualityMonitorModel.data : null;
              final delay = int.tryParse(data?.delay ?? '');
              final status = [
                if (relative) mdGameMouseOnTip(),
                if (delay != null && delay >= 0) tr('延迟 {0} ms', [delay]),
                if (data?.fps != null) '${data!.fps} FPS',
                if (data?.speed != null) data!.speed!,
              ];
              WidgetsBinding.instance.addPostFrameCallback((_) async {
                if (!mounted || !identical(page, _selected?.page)) return;
                void watchUnlock() {
                  if (identical(ffi, _watched)) return;
                  _detachUnlock?.call();
                  _watched = ffi;
                  _detachUnlock = ffi == null
                      ? null
                      : MdAutoUnlockWatcher.attach(
                          context, ffi, () => myDeskDeviceName(ffi.id, ffi));
                  if (isWindows && ready && !fullscreen && rows.length == 1) {
                    unawaited(_fitConnectedWindow(ffi));
                  }
                }
                if (!mdMacSessionCardsEnabled) watchUnlock();
                final pi = ready ? ffi.ffiModel.pi : null;
                final session = page == null ? null : _session(page);
                final snapshot = {
                  'tabs': rows,
                  'selected': page?.sessionId.toString(),
                  'ready': ready,
                  if (isMacOS) ...{
                    if (hideNativeDock != null)
                      'hideFloatingBall': hideNativeDock,
                    // UU Mac: one tab per display of the current device.
                    'displays': [
                      if (pi == null || pi.displays.isEmpty)
                        {'index': 0, 'label': tr('显示屏 {0}', [1])}
                      else
                        for (final (index, display) in pi.displays.indexed)
                          {
                            'index': index,
                            'label': myDeskDisplayLabel(index, display),
                          },
                    ],
                    'currentDisplay': pi == null || pi.displays.isEmpty
                        ? 0
                        : pi.currentDisplay,
                    if (ready && session != null && session.elapsed.isRunning)
                      'connectedAt': _connectedAt(session),
                  },
                  'relative': relative,
                  if (isWindows) 'fullscreen': fullscreen,
                  if (dockEnabled)
                    'fullscreenDock': {
                      ..._fullscreenDock(ready ? ffi : null),
                      if (isWindows) 'hideFloatingBall': hideWindowsBall,
                    },
                  if (delay != null && delay >= 0) ...{
                    'delay': delay,
                    'delayText': tr('{0} ms', [delay]),
                  },
                  'status': status.isEmpty ? tr('等待延迟数据') : status.join(' · '),
                  'labels': {
                    if (isMacOS) ...{
                      'plus': tr('显示屏'),
                      'controlCenter': tr('控制中心'),
                      'secure': tr('连接已加密'),
                      'info': tr('网络延时'),
                    },
                    'display': translate('Select Monitor'),
                    if (MdRemotePanels.enabled) 'info': tr('网络延时'),
                    'control': tr('控制中心'),
                    'files': translate('Transfer file'),
                    'more': tr('更多'),
                    'close': tr('退出远控'),
                    if (isWindows) ...{
                      'minimize': tr('最小化'),
                      'maximize': tr('最大化'),
                      'restore': tr('向下还原'),
                      'closeWindow': tr('关闭'),
                    },
                  },
                };
                final encoded = jsonEncode(snapshot);
                if (_nativeSnapshot == encoded) return;
                _nativeSnapshot = encoded;
                var sent = true;
                await MdRemoteChrome._send<void>(
                    'snapshot', snapshot, () => sent = false);
                if (!mounted || _nativeSnapshot != encoded) return;
                if (!sent) _nativeSnapshot = null;
                if (mdMacSessionCardsEnabled &&
                    identical(page, _selected?.page)) {
                  watchUnlock();
                }
                final hideFloatingBall =
                    isMacOS && sent && dockEnabled && ready && !relative;
                if (_hideMacFloatingBall != hideFloatingBall) {
                  setState(() => _hideMacFloatingBall = hideFloatingBall);
                }
              });
            }

            if (ffi == null) {
              publish();
              return const SizedBox.shrink();
            }
            return ListenableBuilder(
              listenable: dockEnabled
                  ? Listenable.merge([ffi.qualityMonitorModel, ffi.ffiModel])
                  : ffi.qualityMonitorModel,
              builder: (_, __) {
                publish();
                return const SizedBox.shrink();
              },
            );
          }),
        ],
      );

  static Map<String, Object?> _fullscreenDock(FFI? ffi) {
    final model = ffi?.ffiModel;
    final pi = model?.pi;
    final display = pi?.currentDisplay;
    final hasDisplay = pi != null &&
        display != null &&
        display >= 0 &&
        display < pi.displays.length;
    final macLabels = isMacOS
        ? switch (MdI18n.current) {
            MdLang.zhCN => (files: '文件', clipboard: '剪贴板', disconnect: '断开'),
            MdLang.zhTW => (files: '檔案', clipboard: '剪貼簿', disconnect: '中斷'),
            MdLang.en => (
                files: 'Files',
                clipboard: 'Clipboard',
                disconnect: 'Disconnect',
              ),
          }
        : null;
    return {
      'connected': tr('已连接'),
      'viewOnly': model?.viewOnly == true,
      'viewing': tr('观看模式'),
      'disconnect': macLabels?.disconnect ?? translate('Disconnect'),
      'collapse': tr('隐藏工具栏'),
      'expand': tr('显示工具栏'),
      'labels': {
        'display': hasDisplay
            ? (isMacOS
                ? mdMacDisplayTitle(display + 1)
                : tr('显示屏 {0}', [display + 1]))
            : translate(display == kAllDisplayValue
                ? 'All monitors'
                : 'Select Monitor'),
        'keys': tr('键盘'),
        'files': macLabels?.files ?? tr('文件传输'),
        'terminal': tr('终端'),
        'clipboard': macLabels?.clipboard ?? tr('使用剪贴板'),
        'screenshot': tr('截图'),
        'quality': tr('画质'),
        'more': tr('更多'),
      },
      'enabled': {
        'display': pi?.displays.isNotEmpty ?? false,
        'keys': model?.keyboard == true && model?.viewOnly == false,
        'terminal':
            bind.mainGetBuildinOption(key: kOptionHideToolbarTerminal) != 'Y' &&
                !isTerminalMenuHidden(),
        'clipboard': ffi != null && _canSendDockClipboard(ffi),
        'screenshot': ffi != null &&
            bind.mainGetBuildinOption(key: kOptionHideToolbarScreenshot) !=
                'Y' &&
            bind.sessionGetCommonSync(
                    sessionId: ffi.sessionId,
                    key: 'is_screenshot_supported',
                    param: '') ==
                'true',
      },
    };
  }

  static bool _canSendDockClipboard(FFI ffi) {
    final model = ffi.ffiModel;
    return ffi.connType == ConnType.defaultConn &&
        model.keyboard &&
        !model.viewOnly &&
        model.permissions['clipboard'] != false &&
        !model.isPeerAndroid &&
        bind.mainGetBuildinOption(
                key: kOptionHideToolbarSendClipboardKeystrokes) !=
            'Y';
  }

  static MyDeskSessionState _session(RemotePage page) =>
      page.toolbarState as MyDeskSessionState;

  // Rounded so the snapshot stays equal between frames.
  static int _connectedAt(MyDeskSessionState session) {
    final start = DateTime.now().millisecondsSinceEpoch -
        session.elapsed.elapsedMilliseconds;
    return start ~/ 1000 * 1000;
  }

  static Map<String, Object> _tabRow(TabInfo tab, RemotePage page) {
    final session = _session(page);
    final ffi = session.connected.value;
    final ready = isMacOS &&
        ffi != null &&
        !ffi.closed &&
        ffi.ffiModel.waitForFirstImage.isFalse;
    return {
      'sessionID': page.sessionId.toString(),
      'name': myDeskDeviceName(tab.key, ffi, showId: false),
      'unread': UnreadChatCountState.find(tab.key).value,
      if (isMacOS) 'ready': ready,
      if (ready && session.elapsed.isRunning)
        'connectedAt': _connectedAt(session),
    };
  }

  Future<void> _handle(MethodCall call) async {
    final args = call.arguments;
    if (!mounted || args is! Map) return;
    final sessionID = args['sessionID'];
    final target = _state.tabs.firstWhereOrNull(
        (tab) => (tab.page as RemotePage).sessionId.toString() == sessionID);
    if (target == null) return;
    final action = args['action'];
    if (action == 'select') {
      widget.controller.jumpToByKey(target.key);
      return;
    }
    if (action == 'close') {
      if (MdRemotePanels.enabled) {
        await _closeTab(target);
      } else {
        target.onTabCloseButton?.call();
      }
      return;
    }

    final page = target.page as RemotePage;
    final session = _session(page);
    final ffi = session.connected.value;
    final tabMenu = action == 'tabMenu';
    final panels = MdRemotePanels.enabled;
    final fullscreenDock =
        (isWindows || isMacOS) && panels && stateGlobal.fullscreen.value;
    final ready = ffi != null && ffi.ffiModel.waitForFirstImage.isFalse;
    final manager = ffi?.dialogManager;
    final generation = manager == null ? null : mdNativeDismissCount(manager);
    bool current() =>
        mounted &&
        _state.tabs.contains(target) &&
        (tabMenu || identical(_selected, target)) &&
        identical(session.connected.value, ffi) &&
        ffi?.closed != true &&
        (!ready || ffi.ffiModel.waitForFirstImage.isFalse) &&
        (manager == null || mdNativeDismissCount(manager) == generation);
    bool unblocked() =>
        current() &&
        ModalRoute.of(context)?.isCurrent != false &&
        (tabMenu || manager?.hasOverlays != true);
    bool panelCurrent() =>
        unblocked() && ffi?.ffiModel.waitForFirstImage.isFalse == true;
    if (!current()) return;

    Future<int?> present(List<Map<String, Object?>> items,
        {String? title}) async {
      if (!unblocked() || items.isEmpty) return null;
      final args = {'sessionID': sessionID, 'items': items};
      if (isWindows) {
        // Windows replies null on dismissal and raises when it can't present.
        if (!panels) return MdRemoteChrome._send<int>('menu', args);
        final res = await MdRemoteChrome._sendPanel(
            {...args, 'reportUnavailable': true}, method: 'menu');
        if (res.available || !unblocked()) return res.value;
        return _flutterMenu(items, title: title);
      }
      // macOS replies -1 on dismissal; null means presentation failed.
      final choice = await MdRemoteChrome._send<int>('menu', args);
      if (choice != null || !unblocked()) return choice;
      return _flutterMenu(items, title: title);
    }

    Future<({bool available, int? value})> tryPanel(
        Map<String, Object?> state, String token) async {
      if (!panelCurrent() || ffi == null) return (available: true, value: -1);
      final identity = {'sessionID': sessionID, 'panelToken': token};
      return mdWhileRemoteUnblocked(
        ffi,
        panelCurrent,
        () async {
          final args = {
            ...state,
            ...identity,
            'close': translate('Close'),
            if (isWindows && stateGlobal.fullscreen.value) 'above': true,
          };
          if (isWindows) return MdRemoteChrome._sendPanel(args);
          final choice = await MdRemoteChrome._send<int>('panel', args);
          return (available: choice != null, value: choice);
        },
        () => unawaited(MdRemoteChrome._send<void>('panelDismiss', identity)),
      );
    }

    Future<int?> presentPanel(Map<String, Object?> state,
        {Map<String, Object?> Function()? metrics}) async {
      final token = const Uuid().v4();
      void updateMetrics() {
        if (metrics == null || !panelCurrent()) return;
        unawaited(MdRemoteChrome._send<void>('panelUpdate', {
          ...metrics(),
          'sessionID': sessionID,
          'panelToken': token,
        }));
      }

      final monitor = metrics == null ? null : ffi?.qualityMonitorModel;
      monitor?.addListener(updateMetrics);
      final ({bool available, int? value}) res;
      try {
        res = await tryPanel(state, token);
      } finally {
        monitor?.removeListener(updateMetrics);
      }
      if (res.available || !panelCurrent()) return res.value;
      final raw = state['items'];
      final items = raw is List
          ? raw.whereType<Map<String, Object?>>().toList()
          : const <Map<String, Object?>>[];
      final title = state['title'] as String?;
      return isWindows
          ? present(items, title: title)
          : _flutterMenu(items, title: title);
    }

    if (!unblocked()) return;
    Future<void> connectionInfo(FFI ffi) async {
      final token = const Uuid().v4();
      await showMdNativeConnectionInfo(
        ffi,
        session,
        present: (state) => tryPanel(state, token),
        update: (state) async {
          var ok = true;
          await MdRemoteChrome._send<void>('panelUpdate', {
            ...state,
            'sessionID': sessionID,
            'panelToken': token,
          }, () => ok = false);
          return ok;
        },
        fallback: () =>
            showMdConnectionInfo(context, ffi, session, centered: true),
        current: panelCurrent,
      );
    }

    if (panels && action == 'info' && ready) {
      await connectionInfo(ffi);
      return;
    }
    Future<void> confirm(FFI ffi, FutureOr<void> Function() run,
            {bool restart = false}) =>
        mdConfirmRemoteCommand(
          ffi,
          restart: restart,
          name: myDeskDeviceName(ffi.id, ffi),
          current: panelCurrent,
          run: run,
        );
    if (action is String && action.startsWith('display:') && ready) {
      final index = int.tryParse(action.substring('display:'.length));
      final live = ffi.ffiModel.pi;
      if (index != null &&
          index < live.displays.length &&
          live.currentDisplay != index &&
          myDeskCanSwitchDisplay(ffi)) {
        myDeskSwitchDisplay(ffi, index);
      }
      return;
    }
    if (action == 'sessions') {
      // A window holding several devices: the device name switches between them.
      if (_state.tabs.length < 2) return;
      final choice = await present([
        for (final (index, tab) in _state.tabs.indexed)
          {
            't': 'item',
            'id': index,
            'label': myDeskDeviceName(
                tab.key, _session(tab.page as RemotePage).connected.value,
                showId: false),
            'enabled': true,
            if (identical(tab, _selected)) 'checked': true,
          },
      ]);
      if (choice != null && choice >= 0 && choice < _state.tabs.length) {
        widget.controller.jumpToByKey(_state.tabs[choice].key);
      }
      return;
    }
    if (action == 'home') {
      await DesktopMultiWindow.invokeMethod(
          kMainWindowId, kWindowMainWindowOnTop, '');
      return;
    }
    if (action == 'security') {
      if (!isMacOS || !ready || !unblocked()) return;
      final panel = MdSecurityPanel(context, ffi);
      Future<Map<String, Object?>> snapshot() async =>
          {...await panel.state(), 'sessionID': sessionID};
      late final Future<void> Function(Map) handler;
      handler = (args) async {
        if (args['sessionID'] != sessionID) return;
        final id = args['id'];
        if (id is String) panel.act(id, args['value']);
        // Privacy mode answers from the peer; refresh until it settles.
        for (final ms in const [150, 600, 1500]) {
          await Future.delayed(Duration(milliseconds: ms));
          if (!identical(MdRemoteChrome._security, handler) || !current()) {
            return;
          }
          await MdRemoteChrome._send<void>('securityUpdate', await snapshot());
        }
      };
      MdRemoteChrome._security = handler;
      try {
        await MdRemoteChrome._send<void>('security', await snapshot());
      } finally {
        if (identical(MdRemoteChrome._security, handler)) {
          MdRemoteChrome._security = null;
        }
      }
      return;
    }
    if (isMacOS &&
        panels &&
        ready &&
        (action == 'controlCenter' || (fullscreenDock && action == 'more'))) {
      final token = const Uuid().v4();
      final handled = await showMdMacControlCenter(
        context,
        ffi,
        session,
        fullscreen: action == 'more',
        current: panelCurrent,
        consentCurrent: () =>
            current() && ModalRoute.of(context)?.isCurrent != false,
        canSendClipboard: () => _canSendDockClipboard(ffi),
        present: (state) => tryPanel(state, token),
        presentMenu: present,
        onExit: () => _closeTab(target),
        confirmLock: (run) => confirm(ffi, run),
      );
      if (handled || !panelCurrent()) return;
    }
    final windowsCenter = isWindows && action == 'controlCenter';
    final controls = ready &&
            (windowsCenter || action == 'files' || action == 'more')
        ? toolbarControls(context, target.key, ffi)
        : const <TTextMenu>[];
    if (action == 'files') {
      controls
          .firstWhereOrNull(
              (item) => _text(item.child) == translate('Transfer file'))
          ?.onPressed
          ?.call();
      return;
    }
    if (fullscreenDock && ready && action == 'clipboard') {
      if (!panelCurrent() || !_canSendDockClipboard(ffi)) return;
      final chosen = await present([
        {
          't': 'item',
          'id': 0,
          'label': tr('发送剪贴板内容为按键'),
          'enabled': true,
        },
      ]);
      if (chosen != 0 || !panelCurrent() || !_canSendDockClipboard(ffi)) return;

      Future<void> sendClipboardKeystrokes(bool Function() stillCurrent) async {
        bool allowed() => stillCurrent() && _canSendDockClipboard(ffi);
        if (!allowed()) return;
        final value = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (value != null && allowed()) {
          await bind.sessionInputString(sessionId: ffi.sessionId, value: value);
        }
      }

      final pi = ffi.ffiModel.pi;
      final connectionId = ffi.sessionId.toString();
      if (shouldShowWaylandKeyboardPrompt(
        connectionId: connectionId,
        isWaylandPeer: pi.platform == kPeerPlatformLinux && pi.isWayland,
        allowWaylandKeyboardRemembered: mainGetPeerBoolOptionSync(
            target.key, kPeerOptionAllowWaylandKeyboard),
      )) {
        ffi.inputModel.keyboardInputAllowed = false;
        showWaylandKeyboardInputWarningDialog(
          id: target.key,
          connectionId: connectionId,
          ffi: ffi,
          // The Wayland consent dialog is itself a session overlay.
          onEnable: () => sendClipboardKeystrokes(
            () => current() && ModalRoute.of(context)?.isCurrent != false,
          ),
        );
      } else {
        await sendClipboardKeystrokes(panelCurrent);
      }
      return;
    }
    if (fullscreenDock &&
        ready &&
        (action == 'terminal' || action == 'screenshot')) {
      if (action == 'terminal' && ffi.ffiModel.viewOnly) return;
      final item = toolbarControls(context, target.key, ffi).firstWhereOrNull(
          (item) => action == 'terminal'
              ? _text(item.child) == '${translate('Terminal')} (beta)'
              : item.actionId == kShortcutActionScreenshot);
      item?.onPressed?.call();
      return;
    }
    if (ready && fullscreenDock && action == 'quality') {
      if (isWindows) {
        await mdShowWindowsFullscreenQuality(ffi, panelCurrent, presentPanel);
      } else {
        await showMdMacFullscreenQuality(ffi, panelCurrent, presentPanel);
      }
      return;
    }
    if (ready && fullscreenDock && action == 'keys') {
      bool canSendKeys() =>
          panelCurrent() && ffi.ffiModel.keyboard && !ffi.ffiModel.viewOnly;
      if (!canSendKeys()) return;
      final controls = toolbarControls(context, target.key, ffi);
      void Function()? handler(String id) =>
          controls.firstWhereOrNull((item) => item.actionId == id)?.onPressed;
      final sas = handler(kShortcutActionSendCtrlAltDel);
      final lock = handler(kShortcutActionInsertLock);
      final winKey = ffi.ffiModel.isPeerWindows;
      final items = [
        (translate('Insert Ctrl + Alt + Del'), sas != null),
        (tr('锁定被控端'), lock != null),
        ('${translate('Send')} Win', winKey),
      ];
      final chosen = await presentPanel({
        'layout': 'keys',
        'title': tr('键盘'),
        'items': [
          for (final (id, (label, enabled)) in items.indexed)
            {'t': 'item', 'id': id, 'label': label, 'enabled': enabled},
        ],
      });
      if (!canSendKeys()) return;
      switch (chosen) {
        case 0 when ffi.ffiModel.isPeerLinux || ffi.ffiModel.pi.sasEnabled:
          sas?.call();
        case 1 when lock != null:
          await mdConfirmRemoteCommand(ffi,
              restart: false,
              name: myDeskDeviceName(ffi.id, ffi),
              current: canSendKeys,
              run: lock);
        case 2 when ffi.ffiModel.isPeerWindows:
          ffi.inputModel.inputKey('Meta');
      }
      return;
    }
    // The title bar now has one control-center button on Windows. Open the
    // designed panel first and fall back to the unified menu below.
    if (mdNativeSessionCardsAvailable && panels && ready &&
        (action == 'control' ||
            windowsCenter ||
            (fullscreenDock && action == 'more'))) {
      final token = const Uuid().v4();
      final handled = await showMdWindowsControlCenter(
        context,
        ffi,
        session,
        current: panelCurrent,
        present: (state) => tryPanel(state, token),
        pick: presentPanel,
        confirmLock: (run) => confirm(ffi, run),
        canSendClipboard: () => _canSendDockClipboard(ffi),
      );
      if (handled || !panelCurrent()) return;
    }
    if (action == 'control' && ready) {
      await showMdRemoteControlMenu(
        context,
        ffi,
        session,
        present: present,
        current: panelCurrent,
        confirmLock: panels ? (run) => confirm(ffi, run) : null,
        customQuality: panels
            ? (fallback) => mdShowRemoteCustomQuality(ffi, panelCurrent, fallback)
            : null,
      );
      return;
    }

    final fullscreenDisplay = fullscreenDock && action == 'display';
    final options = <(String, FutureOr<void> Function()?, bool)>[];
    void add(String label, FutureOr<void> Function()? run,
            {bool checked = false}) =>
        options.add((label, run, checked));

    final screens = <(String, FutureOr<void> Function()?, bool)>[];
    final menu = windowsCenter ? (ready ? 'display' : 'more') : action;
    switch (menu) {
      case 'display' || 'plus' when ready:
        final pi = ffi.ffiModel.pi;
        final canSwitch = myDeskCanSwitchDisplay(ffi);
        void select(int index) {
          final live = ffi.ffiModel.pi;
          if (myDeskCanSwitchDisplay(ffi) &&
              live.currentDisplay != index &&
              (index == kAllDisplayValue
                  ? live.isSupportMultiDisplay && live.displays.length > 1
                  : index < live.displays.length)) {
            myDeskSwitchDisplay(ffi, index);
          }
        }

        for (final (index, display) in pi.displays.indexed) {
          final label = !fullscreenDisplay
              ? myDeskDisplayLabel(index, display)
              : index == pi.primaryDisplay
                  ? tr('显示屏 {0} ({1})', [index + 1, translate('Primary')])
                  : tr('显示屏 {0}', [index + 1]);
          add(label, canSwitch ? () => select(index) : null,
              checked: pi.currentDisplay == index);
        }
        if (pi.isSupportMultiDisplay && pi.displays.length > 1) {
          add(translate('All monitors'),
              canSwitch ? () => select(kAllDisplayValue) : null,
              checked: pi.currentDisplay == kAllDisplayValue);
          if (!fullscreenDisplay) {
            final individual = bind.sessionGetDisplaysAsIndividualWindows(
                  sessionId: ffi.sessionId,
                ) ==
                'Y';
            add(translate('Show displays as individual windows'), () {
              bind.sessionSetDisplaysAsIndividualWindows(
                  sessionId: ffi.sessionId, value: individual ? 'N' : 'Y');
            }, checked: individual);
          }
        }
        if (windowsCenter) {
          screens.addAll(options);
          options.clear();
          continue more;
        }
      more:
      case 'more':
      case 'tabMenu':
        if (!tabMenu) {
          add(translate('New Connection'), () async {
            await DesktopMultiWindow.invokeMethod(
                kMainWindowId, kWindowMainWindowOnTop, '');
          });
          if (ready && (windowsCenter || !panels)) {
            add(
              tr('网络延时'),
              panels
                  ? () => connectionInfo(ffi)
                  : () => showMdConnectionInfo(context, ffi, session, centered: true),
            );
          }
          if (!windowsCenter) {
            final fullscreen = stateGlobal.fullscreen.value;
            add(translate(fullscreen ? 'Exit Fullscreen' : 'Fullscreen'),
                () => stateGlobal.setFullscreen(!fullscreen));
          }
          if (fullscreenDock && ready) {
            bool canToggleViewOnly() =>
                panelCurrent() &&
                ffi.ffiModel.keyboard &&
                versionCmp(ffi.ffiModel.pi.version, '1.2.0') >= 0 &&
                bind.mainGetBuildinOption(
                        key: kOptionHideToolbarKeyboardSettings) !=
                    'Y';
            if (canToggleViewOnly()) {
              add(tr('启用观看模式'), () {
                if (canToggleViewOnly()) {
                  ffi.shortcutModel.onTriggered(kShortcutActionToggleViewOnly);
                }
              }, checked: ffi.ffiModel.viewOnly);
            }
          }
          if (ffi != null) {
            add(
                translate('Reconnect'),
                () => ffi.ffiModel
                    .reconnect(ffi.dialogManager, ffi.sessionId, false));
          }
        }
        if (_state.tabs.length > 1 && ffi != null) {
          add(translate('Move tab to new window'), () async {
            if (_state.tabs.length < 2) return;
            await DesktopMultiWindow.invokeMethod(
              kMainWindowId,
              kWindowEventMoveTabToNewWindow,
              '${widget.windowId},${target.key},${ffi.sessionId},RemoteDesktop',
            );
          });
        }
        for (final item in controls) {
          if (windowsCenter && const {
            kShortcutActionSendCtrlAltDel,
            kShortcutActionSendClipboardKeystrokes,
            kShortcutActionInsertLock,
            kShortcutActionRefresh,
            kShortcutActionScreenshot,
            kShortcutActionToggleBlockInput,
            kShortcutActionToggleRecording,
          }.contains(item.actionId)) continue;
          final label = _text(item.child);
          if (label != null && label != translate('Transfer file')) {
            if (fullscreenDock &&
                (item.actionId == kShortcutActionSendClipboardKeystrokes ||
                    label == '${translate('Terminal')} (beta)')) continue;
            final requiresInput = fullscreenDock &&
                (item.actionId == kShortcutActionToggleBlockInput ||
                    label == translate('Request Elevation'));
            bool canRun() =>
                !requiresInput ||
                (ffi?.ffiModel.keyboard == true &&
                    ffi?.ffiModel.viewOnly == false);
            if (!canRun()) continue;
            final run = item.onPressed;
            if (panels && ffi != null && run != null) {
              switch (item.actionId) {
                case kShortcutActionRestartRemote:
                  add(
                    label,
                    () => confirm(
                      ffi,
                      () => bind.sessionRestartRemoteDevice(
                          sessionId: ffi.sessionId),
                      restart: true,
                    ),
                  );
                  continue;
                case kShortcutActionInsertLock:
                  add(label, () => confirm(ffi, run));
                  continue;
              }
            }
            add(
                label,
                requiresInput && run != null
                    ? () {
                        if (canRun()) run();
                      }
                    : run);
          }
        }
        if (ready &&
            bind.mainGetLocalOption(key: kOptionHideRecordingButton) != 'Y' &&
            (ffi.recordingModel.start ||
                ffi.ffiModel.permissions['recording'] != false)) {
          add(
              translate(ffi.recordingModel.start
                  ? 'Stop session recording'
                  : 'Start session recording'),
              () => ffi.recordingModel.toggle());
        }
        if (tabMenu) {
          add(translate('Copy Fingerprint'),
              () => onCopyFingerprint(FingerprintState.find(target.key).value));
          add(translate('Close'),
              panels ? () => _closeTab(target) : target.onTabCloseButton);
        }
    }
    if (action == 'controlCenter') {
      await showMdTitleBarControlCenter(
        context,
        ffi,
        session,
        present: present,
        screens: screens,
        extra: options,
        customQuality: windowsCenter && panels && ffi != null
            ? (fallback) => mdShowRemoteCustomQuality(ffi, panelCurrent, fallback)
            : null,
        current: unblocked,
        onExit: () => panels ? _closeTab(target) : target.onTabCloseButton?.call(),
        confirmLock: panels && ffi != null ? (run) => confirm(ffi, run) : null,
      );
      return;
    }
    if (options.isEmpty) return;
    final items = [
      for (final (index, (label, run, checked)) in options.indexed)
        {
          't': 'item',
          'id': index,
          'label': label,
          'enabled': run != null,
          if (checked) 'checked': true,
        },
    ];
    final displayPanel = panels && action == 'display';
    // UU Mac 【+】 lists the session's screens as a plain menu.
    final chosen = displayPanel
        ? await presentPanel({
            'title': translate('Select Monitor'),
            if (fullscreenDisplay) 'layout': 'displays',
            'items': items,
          })
        : await present(items);
    final valid = displayPanel ? panelCurrent() : unblocked();
    if (valid && chosen != null && chosen >= 0 && chosen < options.length) {
      await options[chosen].$2?.call();
    }
  }

  Future<int?> _flutterMenu(List<Map<String, Object?>> items, {String? title}) {
    List<Widget> rows(List<Map<String, Object?>> entries, BuildContext dialog) =>
        entries.map((item) {
          final label = Text(item['label'] as String? ?? '');
          final id = item['id'];
          final hint = item['subtitle'] ?? item['hint'];
          return switch (item['t']) {
            'sep' => const Divider(),
            'sub' => ExpansionTile(
                title: label,
                children: rows(
                    (item['children'] as List).cast<Map<String, Object?>>(),
                    dialog),
              ),
            _ => ListTile(
                title: label,
                subtitle: hint is String ? Text(hint) : null,
                trailing: item['checked'] == true ? const Icon(Icons.check) : null,
                onTap: id is int && id >= 0 && item['enabled'] != false
                    ? () => Navigator.of(dialog).pop(id)
                    : null,
              ),
          };
        }).toList();

    return showDialog<int>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: title == null ? null : Text(title),
        scrollable: true,
        content: SizedBox(width: 320, child: Column(children: rows(items, dialog))),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(),
            child: Text(translate('Close')),
          ),
        ],
      ),
    );
  }

  Future<void> _closeTab(TabInfo tab) async {
    if (tab.onTabCloseButton == null) return;
    if (await canCloseMyDeskSession(context, widget.controller, tab.key) &&
        mounted &&
        _state.tabs.contains(tab)) {
      widget.controller.closeBy(tab.key);
    }
  }

  static String? _text(Widget widget) => switch (widget) {
        Text(:final data) => data,
        Row(children: [Text(:final data), ...]) => data,
        _ => null,
      };
}
