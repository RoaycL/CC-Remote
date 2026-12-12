// Session window while connecting (UU Remote): a light frosted veil over the
// whole window (the blurred wallpaper) and a small frosted, dark-tinted card
// with a spinner and the current step.
// Replaces upstream's 「Connecting...」 loading dialog and the
// 「Connected, waiting for image...」 dialog (custom/apply.py patches
// OverlayDialogManager.showLoading and showConnectedWaitingForImage).
//
// RustDesk reports only two steps (connecting, connected-waiting-for-image);
// the labels in between follow UU's wording and advance on a timer, never
// past 同步连接信息 until the connection is really up.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart'
    show
        CustomAlertDialog,
        DesktopType,
        OverlayDialogManager,
        desktopType,
        isDesktop,
        isWindows,
        translate;
import 'package:flutter_hbb/consts.dart' show kMsgboxTextWaitingForImage;
import 'package:flutter_hbb/models/model.dart' show FfiModel;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:provider/provider.dart';

import '../i18n/i18n.dart';
import '../theme.dart';
import '../wallpaper/wallpaper_service.dart' show MdWallpapers;
import '../windows_ui_font.dart';
import 'windows_remote_connecting.dart';

enum MdConnectingStage { connecting, screen }

/// Shows the card during session connection progress.
bool mdShowConnectingCard(OverlayDialogManager dialogManager, String text,
    VoidCallback? onCancel, String tag) {
  if (!isDesktop) return false;
  if (text != 'Connecting...' &&
      !(isWindows && text == translate('Connecting...'))) {
    return false;
  }
  dialogManager.show(
    (setState, close, context) =>
        _CardDialog(MdConnectingStage.connecting, onCancel),
    tag: tag,
  );
  return true;
}

/// The builder for 「Connected, waiting for image...」, or null to keep the
/// upstream dialog.
CustomAlertDialog? mdConnectingCardFor(
        MdConnectingStage stage, VoidCallback onCancel) =>
    isDesktop ? _CardDialog(stage, onCancel) : null;

/// OverlayDialogManager builders must return a CustomAlertDialog: this one
/// draws only the card (no dialog frame or buttons).
class _CardDialog extends CustomAlertDialog {
  _CardDialog(MdConnectingStage stage, VoidCallback? onCancel)
      : super(
            content: isWindows && desktopType == DesktopType.remote
                ? mdWindowsRemoteConnectingCard(
                    stage == MdConnectingStage.screen
                        ? kMsgboxTextWaitingForImage
                        : 'Connection in progress. Please wait.',
                    onCancel,
                  )
                : MdConnectingCard(stage: stage, onCancel: onCancel),
            onCancel: onCancel);

  @override
  Widget build(BuildContext context) => content;
}

class MdConnectingCard extends StatefulWidget {
  const MdConnectingCard({super.key, required this.stage, this.onCancel});

  final MdConnectingStage stage;

  /// Esc closes the connection (upstream's Cancel button).
  final VoidCallback? onCancel;

  @override
  State<MdConnectingCard> createState() => _MdConnectingCardState();
}

class _MdConnectingCardState extends State<MdConnectingCard>
    with SingleTickerProviderStateMixin {
  // UU ConnectState.* wording, and when each label shows (ms).
  static const _connecting = [
    ('初始化连接', 0),
    ('建立服务器连接', 500),
    ('设置远程会话', 1400),
    ('同步连接信息', 2600),
  ];
  static const _screen = [
    ('连接成功', 0),
    ('正在传输画面', 450),
  ];

  late final AnimationController _spin = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 900))
    ..repeat();
  final _timers = <Timer>[];
  final _focus = FocusNode();
  int _step = 0;

  List<(String, int)> get _steps =>
      widget.stage == MdConnectingStage.connecting ? _connecting : _screen;

  @override
  void initState() {
    super.initState();
    for (var i = 1; i < _steps.length; i++) {
      _timers.add(Timer(Duration(milliseconds: _steps[i].$2), () {
        if (mounted) setState(() => _step = i);
      }));
    }
  }

  @override
  void dispose() {
    for (final t in _timers) {
      t.cancel();
    }
    _spin.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = tr(_steps[_step].$1);
    final dark = MdColors.isMacDark(context);
    final windows = MdWin.on;
    final labelStyle = TextStyle(
      fontFamily: windows ? 'Microsoft YaHei UI' : null,
      fontSize: 13,
      fontWeight: FontWeight.w500,
      color: const Color(0xF2FFFFFF),
      decoration: TextDecoration.none,
    );
    final statusText = Text(
      label,
      key: ValueKey(label),
      style: windows ? mdWindowsUiWeight(labelStyle) : labelStyle,
    );
    return KeyboardListener(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: (e) {
        if (e is KeyDownEvent &&
            e.logicalKey == LogicalKeyboardKey.escape &&
            widget.onCancel != null) {
          widget.onCancel!();
        }
      },
      child: Semantics(
        label: label,
        liveRegion: true,
        child: _ConnectingBackdrop(
          dark: dark,
          child: Center(
            // Frosted glass tinted dark: it sits on the blurred wallpaper,
            // where a solid white card stood out.
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                child: Container(
                  constraints: const BoxConstraints(minWidth: 156),
                  height: 80,
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  decoration: BoxDecoration(
                    color: dark
                        ? const Color(0x99000000)
                        : const Color(0x73000000),
                    borderRadius: BorderRadius.circular(10),
                    border:
                        Border.all(color: const Color(0x1FFFFFFF), width: 0.5),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      RotationTransition(
                        turns: _spin,
                        child: CustomPaint(
                          size: const Size(20, 20),
                          painter: const _RingPainter(Color(0xD9FFFFFF)),
                        ),
                      ),
                      const SizedBox(height: 9),
                      if (windows)
                        statusText
                      else
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 180),
                          child: statusText,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// UU's spinner: a thin grey ring with a short gap.
class _RingPainter extends CustomPainter {
  const _RingPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    final rect = Offset.zero & size;
    canvas.drawArc(
        rect.deflate(1), -math.pi / 2 + 0.35, math.pi * 2 - 0.9, false, paint);
  }

  @override
  bool shouldRepaint(covariant _RingPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// UU: the remote device's wallpaper, blurred under a light veil. Without a
/// shared wallpaper, the official desktop picture of the peer's platform.
class _ConnectingBackdrop extends StatefulWidget {
  const _ConnectingBackdrop({required this.dark, required this.child});

  final bool dark;
  final Widget child;

  @override
  State<_ConnectingBackdrop> createState() => _ConnectingBackdropState();
}

class _ConnectingBackdropState extends State<_ConnectingBackdrop> {
  // Per session window: the card is rebuilt for each connecting stage.
  static final _shared = <String, Uint8List?>{};

  ImageProvider? _image;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_image != null) return;
    FfiModel? model;
    try {
      model = context.read<FfiModel>();
    } catch (_) {
      // Shown outside a remote page: the plain veil.
    }
    final ffi = model?.parent.target;
    final id = ffi?.id ?? '';
    if (id.isEmpty) return;
    _image = AssetImage(_defaultAsset(id, model!.pi.platform));
    if (_shared.containsKey(id)) {
      final bytes = _shared[id];
      if (bytes != null) _image = MemoryImage(bytes);
      return;
    }
    MdWallpapers.fetchFor(id).then((bytes) {
      _shared[id] = bytes;
      if (bytes != null && mounted) {
        setState(() => _image = MemoryImage(bytes));
      }
    });
  }

  static String _defaultAsset(String id, String connectedPlatform) {
    var platform = connectedPlatform;
    if (platform.isEmpty) {
      try {
        final peer = jsonDecode(bind.mainGetPeerSync(id: id));
        platform = '${peer['info']?['platform'] ?? ''}';
      } catch (_) {}
    }
    final p = platform.toLowerCase();
    final name = p.contains('mac')
        ? 'mac'
        : p.contains('windows')
            ? 'windows'
            : p.contains('linux')
                ? 'linux'
                : 'default';
    return 'assets/mydesk_wallpapers/$name.jpg';
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Stack(fit: StackFit.expand, children: [
      ColoredBox(
          color: widget.dark ? MdColors.darkSurface : const Color(0xFFDCDCDE)),
      if (image != null)
        ClipRect(
          child: Transform.scale(
            // Hide the blur's soft edges.
            scale: 1.15,
            child: ImageFiltered(
              imageFilter: ui.ImageFilter.blur(
                  sigmaX: 28, sigmaY: 28, tileMode: TileMode.clamp),
              child: Image(
                image: ResizeImage.resizeIfNeeded(480, null, image),
                fit: BoxFit.cover,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
                frameBuilder: (context, child, frame, sync) => AnimatedOpacity(
                  opacity: sync || frame != null ? 1 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      if (image != null)
        ColoredBox(
            color: widget.dark
                ? const Color(0x59000000)
                : const Color(0x4DFFFFFF)),
      widget.child,
    ]);
  }
}
