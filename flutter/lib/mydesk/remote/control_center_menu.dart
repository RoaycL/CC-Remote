import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/scale.dart';

import 'auto_unlock.dart';
import 'auto_unlock_ui.dart';
import 'session_state.dart';
import '../i18n/i18n.dart';

// UU: menu icons are 20 px on Windows and 18 pt on macOS.
final double _menuIcon = isWindows ? 20 : 18;

const _menuStyle = MenuStyle(
  backgroundColor: WidgetStatePropertyAll(Color(0xeef7f8fa)),
  surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
  elevation: WidgetStatePropertyAll(8),
  padding: WidgetStatePropertyAll(EdgeInsets.all(4)),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(9))),
  ),
);

final _itemStyle = ButtonStyle(
  foregroundColor: WidgetStateProperty.resolveWith(
    (states) => states.contains(WidgetState.disabled)
        ? const Color(0xff82878f)
        : const Color(0xff242931),
  ),
  overlayColor: const WidgetStatePropertyAll(Color(0x252877f5)),
  minimumSize: const WidgetStatePropertyAll(Size(168, 28)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
  textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 12)),
);

String? _shortcutHint(String action) {
  final shortcut = ShortcutDisplay.formatFor(action);
  if (shortcut == null) return null;
  const keys = {'Left': '←', 'Right': '→', 'Up': '↑', 'Down': '↓'};
  final parts = shortcut.split('+');
  final key = keys[parts.last] ?? parts.last;
  final modifiers = parts.take(parts.length - 1);
  if (!isMacOS) return [...modifiers, key].join('+');
  const symbols = {'Control': '⌃', 'Option': '⌥', 'Shift': '⇧', 'Cmd': '⌘'};
  return [
    for (final modifier in symbols.keys)
      if (modifiers.contains(modifier)) symbols[modifier],
    key,
  ].join();
}

class MyDeskControlCenterButton extends StatefulWidget {
  const MyDeskControlCenterButton({
    super.key,
    required this.session,
    required this.onExit,
    this.floating = false,
  });

  final MyDeskSessionState session;
  final VoidCallback? onExit;
  final bool floating;

  @override
  State<MyDeskControlCenterButton> createState() =>
      _MyDeskControlCenterButtonState();
}

class _MyDeskControlCenterButtonState extends State<MyDeskControlCenterButton> {
  final _focusNode = FocusNode(debugLabel: 'MyDesk control center');
  List<Widget> _sessionItems = const [];
  bool _loading = false;
  MdAutoUnlock? _unlock;
  VoidCallback? _detachUnlock;

  // Lock-screen prompts (对方已锁屏 / 自动解锁失败) for this session.
  void _watchAutoUnlock() {
    final ffi = widget.session.connected.value;
    final unlock = ffi?.closed == false ? ffi!.autoUnlock : null;
    if (identical(unlock, _unlock)) return;
    _detachUnlock?.call();
    _unlock = unlock;
    _detachUnlock = unlock == null
        ? null
        : MdAutoUnlockWatcher.attach(
            context,
            ffi!,
            () => myDeskDeviceName(ffi.id, ffi),
          );
  }

  @override
  void dispose() {
    _detachUnlock?.call();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _open(MenuController controller) async {
    if (_loading) return;
    final ffi = widget.session.connected.value;
    if (ffi != null && !ffi.closed) {
      setState(() => _loading = true);
      try {
        _sessionItems = await _SessionMenu(context, ffi, widget.session).load();
      } catch (error, stack) {
        debugPrint('Failed to load MyDesk session controls: $error');
        debugPrintStack(stackTrace: stack);
        _sessionItems = const [];
      }
      if (!mounted) return;
      setState(() => _loading = false);
      if (ffi.closed) return;
    } else {
      setState(() => _sessionItems = const []);
    }
    _focusNode.requestFocus();
    ffi?.inputModel.enterOrLeave(false);
    controller.open();
  }

  @override
  Widget build(BuildContext context) {
    final fullscreen = stateGlobal.fullscreen.value;
    _watchAutoUnlock();
    return MenuAnchor(
      childFocusNode: _focusNode,
      onClose: () => _focusNode.unfocus(
        disposition: UnfocusDisposition.previouslyFocusedChild,
      ),
      consumeOutsideTap: true,
      style: _menuStyle.copyWith(alignment: Alignment.bottomRight),
      alignmentOffset: const Offset(0, 3),
      menuChildren: [
        ..._sessionItems,
        if (_sessionItems.isNotEmpty) const Divider(height: 8),
        _item(
          fullscreen ? tr('退出全屏') : (isMacOS ? tr('进入全屏幕') : tr('全屏')),
          icon: fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
          hint: widget.session.connected.value == null
              ? null
              : _shortcutHint(kShortcutActionToggleFullscreen),
          onPressed: () => stateGlobal.setFullscreen(!fullscreen),
        ),
        _item(
          tr('退出远控'),
          icon: Icons.logout,
          color: const Color(0xffbd353d),
          onPressed: widget.onExit,
        ),
      ],
      builder: (_, controller, __) {
        // Windows title bar: flat icon + label like the native/UU chrome; the
        // floating (fullscreen) and macOS variants keep the filled pill.
        final flat = isWindows && !widget.floating;
        if (widget.floating) {
          // UU fullscreen: a round floating ball that opens the menu.
          return Material(
            color: const Color(0xeef7f8fa),
            shape: const CircleBorder(
                side: BorderSide(color: Color(0x1F000000))),
            elevation: 3,
            child: InkWell(
              focusNode: _focusNode,
              customBorder: const CircleBorder(),
              onTap: _loading
                  ? null
                  : () => controller.isOpen
                      ? controller.close()
                      : _open(controller),
              child: Tooltip(
                message: tr('控制中心'),
                child: const SizedBox(
                  width: 36,
                  height: 36,
                  child: Icon(Icons.tune_rounded,
                      size: 18, color: Color(0xff232933)),
                ),
              ),
            ),
          );
        }
        return TextButton(
          focusNode: _focusNode,
          style: TextButton.styleFrom(
            foregroundColor: const Color(0xff232933),
            backgroundColor: flat
                ? (controller.isOpen ? const Color(0x14000000) : null)
                : widget.floating
                    ? const Color(0xeef7f8fa)
                    : const Color(0xffdfe2e5),
            minimumSize: flat ? const Size(84, 28) : const Size(74, 22),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: EdgeInsets.symmetric(horizontal: flat ? 10 : 8),
            shape: RoundedRectangleBorder(
              borderRadius:
                  BorderRadius.circular(isMacOS ? 5 : (flat ? 5 : 12)),
            ),
            textStyle: TextStyle(
              fontSize: flat ? 13 : 12,
              fontWeight: flat ? FontWeight.w500 : FontWeight.w600,
            ),
          ),
          onPressed: _loading
              ? null
              : () {
                  if (controller.isOpen) {
                    controller.close();
                  } else {
                    _open(controller);
                  }
                },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (flat) ...[
                const Icon(Icons.tune_rounded, size: 16),
                const SizedBox(width: 6),
              ],
              Text(tr('控制中心')),
            ],
          ),
        );
      },
    );
  }
}

Widget _item(
  String label, {
  required VoidCallback? onPressed,
  IconData? icon,
  bool? checked,
  Color? color,
  String? hint,
}) =>
    MenuItemButton(
      style: _itemStyle,
      leadingIcon: checked == true
          ? SizedBox(
              width: _menuIcon,
              child: Text(isMacOS ? '✓' : '•', textAlign: TextAlign.center),
            )
          : Icon(checked == null ? icon : null, size: _menuIcon, color: color),
      trailingIcon: hint == null
          ? null
          : Text(hint, style: const TextStyle(color: Color(0xff626a75))),
      onPressed: onPressed,
      child: Text(label, style: TextStyle(color: color)),
    );

Widget _submenu(String label, IconData icon, List<Widget> children) =>
    SubmenuButton(
      style: _itemStyle,
      menuStyle: _menuStyle,
      leadingIcon: Icon(icon, size: _menuIcon),
      menuChildren: children,
      child: Text(label),
    );

/// UU section title inside a submenu (键盘 / 鼠标 / 麦克风).
Widget _header(String label) => Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
      child: Text(label,
          style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: Color(0xff242931))),
    );

Widget _toggle(String label, TToggleMenu menu) => _item(
      label,
      checked: menu.value,
      onPressed: menu.onChanged == null
          ? null
          : () => menu.onChanged?.call(!menu.value),
    );

Widget _radio(String label, TRadioMenu<String> menu) => _item(
      label,
      checked: menu.value == menu.groupValue,
      onPressed: menu.onChanged == null
          ? null
          : () => menu.onChanged?.call(menu.value),
    );

class _SessionMenu {
  _SessionMenu(this.context, this.ffi, this.session);

  final BuildContext context;
  final FFI ffi;
  final MyDeskSessionState session;

  SessionID get sid => ffi.sessionId;
  String get id => ffi.id;
  FfiModel get model => ffi.ffiModel;
  PeerInfo get pi => model.pi;

  Future<List<Widget>> load() async {
    final controls = toolbarControls(context, id, ffi);
    final (
      views,
      quality,
      toggles,
      scale,
      keyboard,
      fpsOption,
      publicServer,
      customQuality,
    ) = await (
      toolbarViewStyle(context, id, ffi),
      toolbarImageQuality(context, id, ffi),
      toolbarDisplayToggle(context, id, ffi),
      getSessionCustomScalePercent(sid),
      bind.sessionGetKeyboardMode(sessionId: sid),
      bind.sessionGetOption(sessionId: sid, arg: 'custom-fps'),
      bind.mainIsUsingPublicServer(),
      bind.sessionGetCustomImageQuality(sessionId: sid),
    ).wait;
    final fps = int.tryParse(fpsOption ?? '') ?? kDefaultFps.toInt();
    if (!context.mounted || ffi.closed) return [];
    final direct =
        ConnectionTypeState.find(id).direct.value == ConnectionType.strDirect;

    final window = <Widget>[
      for (final menu in views)
        if (menu.value == kRemoteViewStyleAdaptive) _radio(tr('自适应'), menu),
      for (final menu in views)
        if (menu.value == kRemoteViewStyleOriginal)
          _radio(tr('实际大小 1:1'), menu),
    ];
    final display = pi.tryGetDisplayIfNotAllDisplay();
    final displayIndex = pi.currentDisplay;
    // UU Control.Menu.playVoice: a "play remote sound" check, i.e. not muted.
    final mute = toggles
        .where((menu) => menu.actionId == kShortcutActionToggleMute)
        .firstOrNull;
    final sound = mute == null
        ? null
        : _item(
            tr('播放被控端声音'),
            checked: !mute.value,
            onPressed: mute.onChanged == null
                ? null
                : () => mute.onChanged?.call(!mute.value),
          );
    final lockAfter = _displayToggle(
      toggles,
      kShortcutActionToggleLockAfterSessionEnd,
      tr('远程结束后，被控端自动锁屏'),
    );
    final network = _displayToggle(
      toggles,
      kShortcutActionToggleQualityMonitor,
      tr('显示网络状态'),
    );
    final lock = _control(controls, kShortcutActionInsertLock);
    final sas = _control(controls, kShortcutActionSendCtrlAltDel);
    // UU 安全: unlock, then the session-end protections, then 防窥.
    final unlockItems = _unlockItems();
    final privacy = _privacy();
    final security = <Widget>[
      ...unlockItems,
      if (unlockItems.isNotEmpty && (lockAfter != null || lock != null))
        const Divider(height: 8),
      if (lockAfter != null) lockAfter,
      if (lock != null) _item(tr('锁定被控端'), onPressed: lock),
      if (privacy.isNotEmpty) ...[const Divider(height: 8), ...privacy],
    ];
    final peripherals = _peripherals(keyboard, sas);
    final transfer = controls
        .where(
          (menu) => switch (menu.child) {
            Text(:final data) => data == translate('Transfer file'),
            _ => false,
          },
        )
        .firstOrNull
        ?.onPressed;

    final resolutions =
        display == null ? <Widget>[] : _resolutions(displayIndex, display);
    return [
      _submenu(
        display == null ? tr('显示屏') : myDeskDisplayLabel(displayIndex, display),
        Icons.monitor_outlined,
        // UU: resolutions live inside the display submenu, then zoom.
        [
          ...resolutions,
          if (resolutions.isNotEmpty) const Divider(height: 8),
          _submenu(tr('缩放'), Icons.zoom_in, _scale(views, window, scale)),
        ],
      ),
      if (pi.displays.length > 1 && myDeskCanSwitchDisplay(ffi))
        _item(
          tr('切换下一个屏幕'),
          icon: Icons.skip_next,
          hint: _shortcutHint(kShortcutActionSwitchDisplayNext),
          onPressed: () =>
              ffi.shortcutModel.onTriggered(kShortcutActionSwitchDisplayNext),
        ),
      _submenu(
        tr('画质'),
        Icons.image_outlined,
        _quality(quality, toggles, fps, publicServer, direct,
            customQuality?.firstOrNull),
      ),
      _submenu(tr('窗口'), Icons.crop_square, window),
      if (sound != null) _submenu(tr('声音'), Icons.volume_up_outlined, [sound]),
      if (security.isNotEmpty)
        _submenu(tr('安全'), Icons.shield_outlined, security),
      if (peripherals.isNotEmpty)
        _submenu(tr('外设'), Icons.keyboard_outlined, peripherals),
      _submenu(tr('工具'), Icons.build_outlined, [
        if (transfer != null) _item(tr('文件传输'), onPressed: transfer),
        if (model.keyboard &&
            versionCmp(pi.version, '1.2.0') >= 0 &&
            bind.mainGetBuildinOption(
                  key: kOptionHideToolbarKeyboardSettings,
                ) !=
                'Y')
          _item(
            tr('启用观看模式'),
            checked: model.viewOnly,
            onPressed: () =>
                ffi.shortcutModel.onTriggered(kShortcutActionToggleViewOnly),
          ),
        _item(
          tr('显示工具栏'),
          checked: !session.hide.value,
          hint: _shortcutHint(kShortcutActionToggleToolbar),
          onPressed: () => session.switchHide(sid),
        ),
      ]),
      _submenu(tr('更多'), Icons.more_horiz, [
        if (network != null) network,
        _item(
          tr('全屏状态隐藏悬浮球'),
          checked: myDeskHideFloatingBall.value,
          onPressed: () => setMyDeskHideFloatingBall(
              !myDeskHideFloatingBall.value),
        ),
      ]),
    ];
  }

  VoidCallback? _control(List<TTextMenu> controls, String action) =>
      controls.where((menu) => menu.actionId == action).firstOrNull?.onPressed;

  Widget? _displayToggle(
    List<TToggleMenu> toggles,
    String action,
    String label,
  ) {
    final menu = toggles.where((menu) => menu.actionId == action).firstOrNull;
    return menu == null ? null : _toggle(label, menu);
  }

  List<Widget> _resolutions(int index, Display display) {
    if (!model.keyboard ||
        (!display.isVirtualDisplayResolution && pi.resolutions.length < 2)) {
      return [];
    }
    final original = pi.resolutions.any(
      (size) =>
          size.width == display.originalWidth &&
          size.height == display.originalHeight,
    );
    final currentW = (display.width / display.scale).round();
    final currentH = (display.height / display.scale).round();

    void change(int width, int height) {
      if (ffi.closed || pi.currentDisplay != index) return;
      bind.sessionChangeResolution(
        sessionId: sid,
        display: index,
        width: width,
        height: height,
      );
    }

    // UU 跟随当前显示屏: the remote takes this computer's main-display size
    // (any size on a virtual display, otherwise an exact supported mode).
    Resolution? local;
    try {
      final main = jsonDecode(bind.mainGetMainDisplay());
      final w = main['w'], h = main['h'];
      if (w is int && h is int) local = Resolution(w, h);
    } catch (_) {}
    final fitLocal = local == null
        ? null
        : display.isVirtualDisplayResolution
            ? local
            : pi.resolutions
                .where(
                    (r) => r.width == local!.width && r.height == local.height)
                .firstOrNull;

    return [
      _item(
        tr('跟随当前显示屏'),
        checked: fitLocal != null &&
            fitLocal.width == currentW &&
            fitLocal.height == currentH,
        hint: local == null ? null : '${local.width}×${local.height}',
        onPressed: fitLocal == null
            ? null
            : () => change(fitLocal.width, fitLocal.height),
      ),
      if (original)
        _item(
          tr('跟随被控端'),
          checked: display.isOriginalResolution,
          hint: '${display.originalWidth}×${display.originalHeight}',
          onPressed: () =>
              change(display.originalWidth, display.originalHeight),
        ),
      if (pi.resolutions.isNotEmpty)
        _submenu(tr('其他分辨率'), Icons.monitor_outlined, [
          for (final size in pi.resolutions)
            _item(
              '${size.width}×${size.height}',
              checked: size.width == currentW && size.height == currentH,
              onPressed: () => change(size.width, size.height),
            ),
        ]),
      if (pi.platform == kPeerPlatformMacOS)
        _item(
          tr('因系统限制，非 Mac 内建屏部分分辨率无法设置。'),
          onPressed: null,
        ),
    ];
  }

  List<Widget> _scale(
    List<TRadioMenu<String>> views,
    List<Widget> window,
    int scale,
  ) {
    final custom = views.firstWhere(
      (menu) => menu.value == kRemoteViewStyleCustom,
    );
    final percents = {
      ...[100, 125, 150, 175, 200],
      scale,
    }.toList()
      ..sort();
    return [
      ...window,
      _submenu(tr('自定义缩放'), Icons.zoom_in, [
        for (final percent in percents)
          _item(
            '$percent%',
            checked: custom.groupValue == custom.value && scale == percent,
            onPressed: () async {
              await bind.sessionSetFlutterOption(
                sessionId: sid,
                k: kCustomScalePercentKey,
                v: '$percent',
              );
              if (!ffi.closed) custom.onChanged?.call(custom.value);
            },
          ),
      ]),
    ];
  }

  List<Widget> _quality(
    List<TRadioMenu<String>> quality,
    List<TToggleMenu> toggles,
    int fps,
    bool publicServer,
    bool direct,
    int? customValue,
  ) {
    final preferred = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
    final automaticPreset = isMacOS && preferred != kRemoteImageQualityCustom
        ? preferred
        : kRemoteImageQualityBalanced;
    final auto = quality
            .where((menu) => menu.value == automaticPreset)
            .firstOrNull ??
        quality.firstWhere((menu) => menu.value == kRemoteImageQualityBalanced);
    final custom = quality
        .where((menu) => menu.value == kRemoteImageQualityCustom)
        .firstOrNull;
    final group = quality.firstOrNull?.groupValue;
    final isCustom = group == kRemoteImageQualityCustom;
    final trueColor = toggles
        .where((menu) => menu.actionId == kShortcutActionToggleTrueColor)
        .firstOrNull;
    final fpsAllowed =
        (!publicServer || direct) && versionCmp(pi.version, '1.2.0') >= 0;
    // Bitrate above 100 % needs a 1.2.2+ peer off the public server.
    final allowMore =
        (!publicServer || direct) && versionCmp(pi.version, '1.2.2') >= 0;

    // UU Control.Menu.Quality.*: 原画 / 蓝光 / 超清 / 高清 / 省流 map onto
    // custom bitrate ratios (custom quality q → ratio q/50); 自动 keeps the
    // adaptive preset. Resolution caps come from the controlled side later.
    // UU: 原画 / 超清 / 高清, roughly 30 / 14 / 8 Mbps at 1080p.
    final tiers = <(String, int)>[
      (tr('原画'), allowMore ? 150 : 100),
      (tr('超清'), allowMore ? 75 : 60),
      (tr('高清'), allowMore ? 40 : 35),
    ];
    Future<void> keepFps() async {
      // A non-custom preset resets the peer to 30 fps; re-send the choice.
      if (fpsAllowed && fps != kDefaultFps.toInt()) {
        await bind.sessionSetCustomFps(sessionId: sid, fps: fps);
      }
    }

    Future<void> pickTier(int value) async {
      await bind.sessionSetCustomImageQuality(sessionId: sid, value: value);
      await bind.sessionSetImageQuality(
          sessionId: sid, value: kRemoteImageQualityCustom);
      await keepFps();
    }

    final known = tiers.any((t) => t.$2 == customValue);
    final fpsItems = [
      if (fpsAllowed)
        // UU Control.Menu.FrameLimit: 144 / 90 / 60 (推荐) / 30.
        for (final value in [30, 60, 90, 144])
          _item(
            tr('{0} 帧', [value]),
            checked: value == fps,
            hint: value == 60 ? tr('推荐') : null,
            onPressed: () =>
                bind.sessionSetCustomFps(sessionId: sid, fps: value),
          ),
    ];
    return [
      _item(
        tr('自动'),
        checked: !isCustom,
        onPressed: () async {
          await bind.sessionSetImageQuality(sessionId: sid, value: auto.value);
          await keepFps();
        },
      ),
      for (final (label, value) in tiers)
        _item(
          label,
          checked: isCustom && customValue == value,
          onPressed: () => pickTier(value),
        ),
      if (custom != null)
        _submenu(tr('自定义'), Icons.tune, [
          _item(
            tr('启用自定义码率'),
            checked: isCustom && !known,
            onPressed: () => custom.onChanged?.call(custom.value),
          ),
        ]),
      // UU: frame rates sit inline, highest first, between dividers.
      if (fpsItems.isNotEmpty) ...[
        const Divider(height: 8),
        ...fpsItems.reversed,
      ],
      // UU: 真彩 / 常规色彩 as a radio pair.
      if (trueColor != null) ...[
        const Divider(height: 8),
        _item(
          tr('真彩'),
          checked: trueColor.value,
          onPressed: trueColor.onChanged == null || trueColor.value
              ? null
              : () => trueColor.onChanged?.call(true),
        ),
        _item(
          tr('常规色彩'),
          checked: !trueColor.value,
          onPressed: trueColor.onChanged == null || !trueColor.value
              ? null
              : () => trueColor.onChanged?.call(false),
        ),
      ],
      if (direct) ...[
        const Divider(height: 8),
        MenuItemButton(
          style: _itemStyle.copyWith(
            padding: const WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 8, vertical: 5)),
          ),
          leadingIcon: SizedBox(width: _menuIcon),
          onPressed: () => model.reconnect(ffi.dialogManager, sid, true),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(tr('使用安全中转连接')),
              const SizedBox(height: 2),
              Text(tr('画面卡顿时，可提升流畅度'),
                  style: const TextStyle(
                      fontSize: 11, color: Color(0xff82878f))),
            ],
          ),
        ),
      ],
    ];
  }

  // 解锁被控端 / 锁屏密码 (Windows and macOS peers, remote control only).
  List<Widget> _unlockItems() {
    final unlock = ffi.autoUnlock;
    if (unlock == null ||
        model.viewOnly ||
        !mdOsPasswordSupported(pi.platform)) {
      return [];
    }
    final name = myDeskDeviceName(id, ffi);
    final locked = switch (unlock.state) {
      MdAutoUnlockState.locked ||
      MdAutoUnlockState.failed ||
      MdAutoUnlockState.needsPassword =>
        true,
      _ => false,
    };
    return [
      if (locked)
        _item(
          tr('解锁被控端'),
          icon: Icons.lock_open_rounded,
          onPressed:
              model.keyboard ? () => mdUnlockSession(context, ffi, name) : null,
        ),
      _item(
        unlock.hasSavedPassword ? tr('锁屏密码（已保存）') : tr('锁屏密码…'),
        icon: Icons.password_rounded,
        onPressed: () => mdEditOsPassword(context, id, name),
      ),
    ];
  }

  List<Widget> _privacy() {
    final privacy = PrivacyModeState.find(id);
    if (privacy.value.isEmpty &&
        (!pi.features.privacyMode || !model.keyboard)) {
      return [];
    }
    final options = toolbarPrivacyMode(privacy, context, id, ffi);
    return switch (options.length) {
      0 => [],
      1 => [_toggle(tr('被控端防窥模式'), options.single)],
      _ => [
          _submenu(tr('被控端防窥模式'), Icons.visibility_off_outlined, [
            for (final menu in options)
              _toggle(_menuLabel(menu.child, tr('防窥模式')), menu),
          ]),
        ],
    };
  }

  List<Widget> _peripherals(String? keyboard, VoidCallback? sas) {
    final enabled = model.keyboard && !model.viewOnly;
    final modeLabels = {
      kKeyMapMode: tr('映射模式'),
      kKeyTranslateMode: tr('翻译模式'),
      kKeyLegacyMode: tr('兼容模式'),
    };
    final modes = modeLabels.keys
        .where(
          (mode) =>
              (!pi.isWayland || mode == kKeyMapMode) &&
              bind.sessionIsKeyboardModeSupported(sessionId: sid, mode: mode),
        )
        .toList();
    if (isInputSourceFlutter && modes.contains(kKeyMapMode)) {
      modes.retainWhere((mode) => mode == kKeyMapMode);
    } else if (isInputSourceFlutter && modes.contains(kKeyLegacyMode)) {
      modes.retainWhere((mode) => mode == kKeyLegacyMode);
    }
    final mouse = toolbarKeyboardToggles(ffi);
    return [
      if ((model.keyboard && modes.isNotEmpty) || sas != null)
        _header(tr('键盘')),
      if (model.keyboard && modes.isNotEmpty)
        _submenu(tr('键盘模式'), Icons.keyboard_outlined, [
          for (final mode in modes)
            _item(
              modeLabels[mode]!,
              checked: mode == (keyboard ?? kKeyLegacyMode),
              onPressed: enabled
                  ? () async {
                      await bind.sessionSetKeyboardMode(
                        sessionId: sid,
                        value: mode,
                      );
                      if (!ffi.closed) {
                        await ffi.inputModel.updateKeyboardMode();
                      }
                    }
                  : null,
            ),
        ]),
      if (sas != null) _item(tr('发送 Ctrl+Alt+Del'), onPressed: sas),
      if (mouse.isNotEmpty) ...[
        const Divider(height: 8),
        _header(tr('鼠标')),
      ],
      for (final menu in mouse)
        _toggle(_menuLabel(menu.child, tr('鼠标选项')), menu),
    ];
  }
}

String _menuLabel(Widget child, String fallback) => switch (child) {
      Text(data: final String label) => label,
      _ => fallback,
    };
