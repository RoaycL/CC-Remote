import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../i18n/i18n.dart';
import '../native/md_macos_session_dialog.dart';
import '../native/md_native.dart';
import '../native/md_windows_session_cards.dart';
import '../theme.dart';
import '../widgets/md_dialog.dart';

/// Local option: minutes without input before the remote picture pauses;
/// '0' turns it off. Default 30.
const mdIdlePauseKey = 'md-idle-pause';
const mdIdlePauseDefault = 30;
const mdIdlePauseChoices = [0, 10, 30, 60];

int mdIdlePauseMinutes() {
  final v = int.tryParse(bind.mainGetLocalOption(key: mdIdlePauseKey));
  return v ?? mdIdlePauseDefault;
}

/// 空闲时暂停远控画面: after N minutes without keyboard or mouse input on this
/// session the peer stops sending video (saves bandwidth and the remote's
/// CPU); a card over the picture resumes it. The connection stays up.
class MdIdlePause extends StatefulWidget {
  const MdIdlePause({super.key, required this.ffi, required this.child});

  final FFI ffi;
  final Widget child;

  @override
  State<MdIdlePause> createState() => _MdIdlePauseState();
}

class _MdIdlePauseState extends State<MdIdlePause> {
  Timer? _timer;
  bool _paused = false;
  bool _showingNative = false;
  VoidCallback? _dismissWindowsPause;
  int _minutes = mdIdlePauseDefault;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _tick());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _dismissWindowsPause?.call();
    super.dispose();
  }

  void _tick() {
    final ffi = widget.ffi;
    if (_paused || ffi.closed || !mounted) return;
    if (ffi.ffiModel.viewOnly || !ffi.ffiModel.pi.isSet.isTrue) return;
    final minutes = mdIdlePauseMinutes();
    if (minutes <= 0) return;
    final idle = int.tryParse(bind.sessionGetCommonSync(
                sessionId: ffi.sessionId, key: 'md-idle-seconds', param: '') ??
            '') ??
        0;
    if (idle < minutes * 60) return;
    final owner = mdMacSessionCardsEnabled
        ? MdMacSessionOwner.find(ffi.sessionId, ffi.dialogManager)
        : null;
    if (mdMacSessionCardsEnabled &&
        (owner?.selected != true ||
            // The video subscription belongs to the shared connection.
            bind.peerGetSessionsCount(id: ffi.id, connType: ffi.connType.index) !=
                1)) {
      return;
    }
    if (mdWindowsSessionCardsEnabled &&
        (!mdWindowsRemoteSessionCurrent(ffi) ||
            bind.peerGetSessionsCount(id: ffi.id, connType: ffi.connType.index) !=
                1)) {
      return;
    }
    unawaited(bind.sessionSetCommon(
        sessionId: ffi.sessionId, key: 'md-video-pause', value: 'Y'));
    setState(() {
      _paused = true;
      _minutes = minutes;
      _showingNative = owner != null;
    });
    if (owner != null) {
      unawaited(_showNativePause(owner));
    } else if (mdWindowsRemoteSessionCurrent(ffi)) {
      unawaited(_showWindowsPause(ffi, minutes));
    }
  }

  Future<void> _showWindowsPause(FFI ffi, int minutes) async {
    final manager = ffi.dialogManager;
    final generation = mdNativeDismissCount(manager);
    setState(() => _showingNative = true);
    final reply = await mdWindowsSessionCard(
      ffi,
      title: tr('已暂停远控画面'),
      message: tr('{0} 分钟内没有操作，已暂停画面以节省流量和被控端资源。', ['$minutes']),
      buttons: [tr('恢复画面')],
      style: 'session-paused',
      onDismissHandle: (dismiss) => _dismissWindowsPause = dismiss,
    );
    if (!mounted || !identical(widget.ffi, ffi)) return;
    _dismissWindowsPause = null;
    if (reply?.button == 0 &&
        mdNativeDismissCount(manager) == generation &&
        mdWindowsRemoteSessionCurrent(ffi)) {
      _resume();
    } else {
      setState(() => _showingNative = false);
    }
  }

  Future<void> _showNativePause(MdMacSessionOwner owner) async {
    final reply = await owner.show(
      layout: 'paused',
      title: tr('已暂停远控画面'),
      message:
          tr('{0} 分钟内没有操作，已暂停画面以节省流量和被控端资源。', ['$_minutes']),
      buttons: [tr('恢复画面')],
    );
    if (!mounted || !identical(widget.ffi, owner.ffi)) return;
    if (reply?.button == 0) {
      _resume();
    } else {
      setState(() => _showingNative = false);
    }
  }

  void _resume() {
    if (!_paused) return;
    final ffi = widget.ffi;
    if (!ffi.closed) {
      unawaited(bind.sessionSetCommon(
          sessionId: ffi.sessionId, key: 'md-video-pause', value: 'N'));
    }
    setState(() {
      _paused = false;
      _showingNative = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_paused) return widget.child;
    if (_showingNative) return AbsorbPointer(child: widget.child);
    return Stack(fit: StackFit.expand, children: [
      widget.child,
      // Swallow pointer input so nothing reaches the paused remote.
      MouseRegion(
        cursor: SystemMouseCursors.basic,
        opaque: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {},
          child: ColoredBox(
            color: Colors.black.mdAlpha(0.45),
            child: Center(child: _card(context)),
          ),
        ),
      ),
    ]);
  }

  Widget _card(BuildContext context) {
    return Container(
      width: 320,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      decoration: BoxDecoration(
        color: MdColors.adaptive(context, Colors.white, MdColors.darkRaised),
        borderRadius: BorderRadius.circular(8),
        boxShadow: const [
          BoxShadow(color: Color(0x29000000), blurRadius: 16, offset: Offset(0, 4)),
        ],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.pause_circle_outline, size: 40, color: MdColors.accent),
        const SizedBox(height: 12),
        Text(tr('已暂停远控画面'),
            style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: MdColors.primaryText(context))),
        const SizedBox(height: 8),
        Text(
          tr('{0} 分钟内没有操作，已暂停画面以节省流量和被控端资源。', ['$_minutes']),
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: 13, height: 1.5, color: MdColors.secondaryText(context)),
        ),
        const SizedBox(height: 18),
        MdButton(
            label: tr('恢复画面'), kind: MdButtonKind.primary, onTap: _resume),
      ]),
    );
  }
}
