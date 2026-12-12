// Prompt shown when a device answered directly (same network, or a typed IP
// address) but its identity could not be checked against the ID server or an
// earlier connection (T52), or when it only speaks the old unencrypted
// protocol (T114). Nothing is sent to the peer — not even the password —
// until the user decides.
import 'dart:async';

import 'package:flutter/material.dart';
import '../windows_ui_font.dart';
import 'package:flutter_hbb/common.dart';

import '../i18n/i18n.dart';
import '../lan/session.dart';
import '../native/md_native.dart';
import '../theme.dart';
import 'md_dialog.dart';
import 'md_overlay_dialog.dart';

const _kWarnBg = Color(0xFFFFF4E5);
const _kWarn = Color(0xFFC77700);

/// [encrypted] is false for a peer on the old protocol; [fingerprint] is
/// the key the peer presented (empty when it has none).
void showMdLanUnverified(OverlayDialogManager dialogManager,
    MyDeskLanSession lan, String requestId, String peerId,
    {required bool encrypted,
    String fingerprint = '',
    bool Function()? stillCurrent}) {
  if (requestId.isEmpty) return;
  final title = encrypted ? tr('无法确认对方身份') : tr('连接未加密');
  final lines = encrypted
      ? [
          tr('找到了设备 {0}，但现在无法通过服务器核实它的身份，也没有与它连接过的记录。', [peerId]),
          fingerprint.isNotEmpty
              ? tr('可以在对方设备的「设置 › 网络」中核对身份指纹，一致后再继续。继续之前不会发送密码。')
              : tr('同一网络里的其他设备可能冒充它。确认这就是你要连接的电脑后再继续；继续之前不会发送密码。'),
        ]
      : [
          tr('{0} 使用旧版协议，无法加密，也无法核实它的身份。', [peerId]),
          tr('之后的画面和键盘输入都不加密，同一网络中的其他人可能看到。只在可信的网络中继续。'),
        ];

  final generation = mdNativeDismissCount(dialogManager);
  var answered = false;
  bool current() =>
      !answered &&
      lan.pendingRequests.contains(requestId) &&
      stillCurrent?.call() != false &&
      mdNativeDismissCount(dialogManager) == generation;

  void decide(bool allow, {bool closeOwner = true}) {
    if (answered || !lan.pendingRequests.contains(requestId)) return;
    final active = current();
    answered = true;
    unawaited(lan.decide(requestId, allow: allow && active));
    if (!allow && active && closeOwner) closeConnection(id: peerId);
  }

  // Native alert sheet when supported by the window's host. 取消连接 is the default.
  if (mdNativeAlertsAvailable) {
    // WinUI queues the confirmation behind Connecting until it is dismissed.
    mdNativeDismissConnectingFor(dialogManager);
    final fingerprintLine = encrypted && fingerprint.isNotEmpty
        ? '\n\n${tr('对方身份指纹')}\n$fingerprint'
        : '';
    mdNativeAlert(
      title: title,
      message: lines.join('\n\n') + fingerprintLine,
      buttons: [tr('取消连接'), tr('仍然连接')],
      style: 'lan-unverified',
      cancel: 0,
      lanVerification: {
        'intro': lines.first,
        if (encrypted && fingerprint.isNotEmpty) ...{
          'fingerprintLabel': tr('对方身份指纹'),
          'fingerprint': fingerprint,
        },
        'guidance': lines.last,
      },
      owner: dialogManager,
    ).then((reply) {
      if (!current()) {
        decide(false, closeOwner: false);
      } else if (reply == null) {
        _showFlutter(dialogManager, title, lines, encrypted, fingerprint,
            requestId, decide);
      } else if (reply.button >= 0) {
        decide(reply.button == 1);
      } else {
        // Closed with the session.
        decide(false, closeOwner: false);
      }
    });
    return;
  }
  _showFlutter(
      dialogManager, title, lines, encrypted, fingerprint, requestId, decide);
}

void _showFlutter(
    OverlayDialogManager dialogManager,
    String title,
    List<String> lines,
    bool encrypted,
    String fingerprint,
    String requestId,
    void Function(bool allow) decide) {
  const body =
      TextStyle(fontSize: 13, height: 1.5, color: MdColors.textSecondary);
  dialogManager.show(
    (setState, close, context) {
      void answer(bool allow) {
        close();
        decide(allow);
      }

      return MdOverlayDialog(
        onEscape: () => answer(false),
        child: MdDialogFrame(
          width: 400,
          title: title,
          actions: [
            MdButton(label: tr('取消连接'), onTap: () => answer(false)),
            MdButton(
              label: tr('仍然连接'),
              kind: MdButtonKind.primary,
              onTap: () => answer(true),
            ),
          ],
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: _kWarnBg,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(
                    encrypted ? Icons.lan_outlined : Icons.lock_open_rounded,
                    size: 20,
                    color: _kWarn),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(lines.first, style: body),
                    if (encrypted && fingerprint.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF6F7F9),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(tr('对方身份指纹'),
                                style: const TextStyle(
                                    fontSize: 11.5, color: MdColors.textMuted)),
                            const SizedBox(height: 3),
                            SelectableText(fingerprint,
                                style: TextStyle(
                                    fontSize: 12.5,
                                    height: 1.4,
                                    fontFamily: mdWindowsUiFontFamily ?? 'Menlo',
                                    fontFamilyFallback: [
                                      'Consolas',
                                      'monospace'
                                    ],
                                    color: MdColors.textPrimary)),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(lines.last, style: body),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
    tag: 'md-lan-unverified-$requestId',
  );
}
