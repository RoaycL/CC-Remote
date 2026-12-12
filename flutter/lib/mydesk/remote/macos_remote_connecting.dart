import 'dart:async';

import 'package:flutter/rendering.dart'
    show PlatformViewHitTestBehavior, RenderAppKitView;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart'
    show
        CustomAlertDialog,
        OverlayDialogManager,
        closeConnection,
        isMacOS,
        translate;
import 'package:flutter_hbb/consts.dart' show kMsgboxTextWaitingForImage;
import 'package:flutter_hbb/models/model.dart' show FFI;

import '../i18n/i18n.dart' show MdI18n, MdLang;
import '../native/md_native.dart'
    show mdNativeAvailable, mdNativeCall, mdNativeDismissCount;
import 'connecting_card.dart' show MdConnectingStage, mdConnectingCardFor;
import 'session_state.dart' show myDeskDeviceName;

const _viewType = 'mydesk/remote_connecting';
const _background = Color(0xfff3f4f1);
final _sessions = Expando<FFI>();
Future<bool>? _available;

int? mdAttachMacRemoteConnecting(FFI ffi) {
  if (!isMacOS || !mdNativeAvailable) return null;
  _sessions[ffi.dialogManager] = ffi;
  return mdNativeDismissCount(ffi.dialogManager);
}

bool mdMacRemoteInitialWaitingIsCurrent(FFI ffi, int generation) =>
    !ffi.closed &&
    ffi.ffiModel.waitForFirstImage.value &&
    mdNativeDismissCount(ffi.dialogManager) == generation;

String? mdMacRemoteLoadingMessage(OverlayDialogManager manager, String text) {
  final ffi = _sessions[manager];
  if (ffi == null || ffi.closed || ffi.id.isEmpty) return null;
  if (text == 'Connecting...' || text == translate('Connecting...')) {
    return translate('Connection in progress. Please wait.');
  }
  if (text == 'Logging in...' || text == translate('Logging in...')) {
    return translate('Logging in...');
  }
  return null;
}

CustomAlertDialog? mdMacRemoteWaitingForImage(
    OverlayDialogManager manager, VoidCallback onCancel) {
  final ffi = _sessions[manager];
  if (ffi == null || ffi.closed || ffi.ffiModel.isRefreshing) return null;
  final fallback = mdConnectingCardFor(MdConnectingStage.screen, onCancel);
  if (fallback == null) return null;

  final waiting = translate(kMsgboxTextWaitingForImage);
  final transport = switch (ffi.ffiModel.direct) {
    true => translate('Direct Connection'),
    false => translate('Relay Connection'),
    null => '',
  };
  final message = transport.isEmpty ? waiting : '$transport · $waiting';
  return mdMacRemoteWaitingDialog(manager, message, fallback);
}

CustomAlertDialog mdMacRemoteWaitingDialog(
    OverlayDialogManager manager, String message, CustomAlertDialog fallback) {
  final ffi = _sessions[manager];
  if (ffi == null || ffi.closed) return fallback;

  final generation = mdNativeDismissCount(manager);
  void cancel() {
    if (ffi.closed || mdNativeDismissCount(manager) != generation) return;
    manager.dismissAll();
    closeConnection(id: ffi.id);
  }

  final name = myDeskDeviceName(ffi.id, ffi, showId: true);
  final title = switch (MdI18n.current) {
    MdLang.zhCN => '正在连接$name',
    MdLang.zhTW => '正在連線至$name',
    MdLang.en => 'Connecting to $name',
  };
  return _MacWaitingDialog(FutureBuilder<bool>(
    future: _available ??= mdNativeCall<bool>('remoteConnectingAvailable')
        .then((available) => available == true),
    builder: (context, snapshot) {
      if (snapshot.hasError || snapshot.data == false) return fallback;
      if (!snapshot.hasData) {
        return const SizedBox.expand(child: ColoredBox(color: _background));
      }
      return _MacWaitingView(
        title: title,
        message: message,
        onCancel: cancel,
        fallback: fallback,
      );
    },
  ));
}

class _MacWaitingDialog extends CustomAlertDialog {
  const _MacWaitingDialog(Widget content) : super(content: content);

  @override
  Widget build(BuildContext context) => content;
}

class _MacWaitingView extends StatefulWidget {
  const _MacWaitingView({
    required this.title,
    required this.message,
    required this.onCancel,
    required this.fallback,
  });

  final String title;
  final String message;
  final VoidCallback onCancel;
  final CustomAlertDialog fallback;

  @override
  State<_MacWaitingView> createState() => _MacWaitingViewState();
}

class _MacWaitingViewState extends State<_MacWaitingView> {
  final _focus = FocusNode();
  late final _creation = _createView();
  AppKitViewController? _controller;
  MethodChannel? _channel;

  Future<AppKitViewController?> _createView() async {
    // Await creation here so a platform view error can show the Flutter card.
    final id = platformViewsRegistry.getNextPlatformViewId();
    final controller = await PlatformViewsService.initAppKitView(
      id: id,
      viewType: _viewType,
      layoutDirection: Directionality.of(context),
      creationParams: {
        'title': widget.title,
        'message': widget.message,
        'cancel': translate('Cancel'),
      },
      creationParamsCodec: const StandardMessageCodec(),
      onFocus: () {
        if (mounted) _focus.requestFocus();
      },
    );
    if (!mounted) {
      await controller.dispose();
      return null;
    }
    _controller = controller;
    final channel = MethodChannel('$_viewType/$id');
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (mounted && call.method == 'cancel') widget.onCancel();
    });
    return controller;
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    unawaited(_controller?.dispose());
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<AppKitViewController?>(
        future: _creation,
        builder: (context, snapshot) {
          if (snapshot.hasError) return widget.fallback;
          final controller = snapshot.data;
          if (controller == null) {
            return const SizedBox.expand(child: ColoredBox(color: _background));
          }
          return CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): widget.onCancel,
            },
            child: Focus(
              focusNode: _focus,
              autofocus: true,
              child: SizedBox.expand(
                child: ColoredBox(
                  color: _background,
                  child: _AppKitWaitingSurface(controller),
                ),
              ),
            ),
          );
        },
      );
}

class _AppKitWaitingSurface extends LeafRenderObjectWidget {
  const _AppKitWaitingSurface(this.controller);

  final AppKitViewController controller;

  @override
  RenderAppKitView createRenderObject(BuildContext context) => RenderAppKitView(
        viewController: controller,
        hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        gestureRecognizers: const {},
      );
}
