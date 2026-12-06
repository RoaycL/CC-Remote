// Prompt shown when a device answered on the local network but its identity
// could not be checked against the ID server or an earlier connection (T52).
// Nothing is sent to the peer — not even the password — until the user decides.
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';

import '../i18n/i18n.dart';
import '../lan/session.dart';
import '../theme.dart';
import 'md_dialog.dart';
import 'md_overlay_dialog.dart';

const _kWarnBg = Color(0xFFFFF4E5);
const _kWarn = Color(0xFFC77700);

void showMdLanUnverified(OverlayDialogManager dialogManager,
    MyDeskLanSession lan, String requestId, String peerId,
    {required bool encrypted}) {
  if (requestId.isEmpty) return;
  dialogManager.show(
    (setState, close, context) {
      void cancel() {
        close();
        lan.decide(requestId, allow: false);
        closeConnection();
      }

      void proceed() {
        close();
        lan.decide(requestId, allow: true);
      }

      return MdOverlayDialog(
        onEscape: cancel,
        child: MdDialogFrame(
          width: 400,
          title: tr('无法确认对方身份'),
          actions: [
            MdButton(label: tr('取消连接'), onTap: cancel),
            MdButton(
              label: tr('仍然连接'),
              kind: MdButtonKind.primary,
              onTap: proceed,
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
                child: const Icon(Icons.lan_outlined, size: 20, color: _kWarn),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      encrypted
                          ? tr('在局域网中找到了设备 {0}，但现在无法通过服务器核实它的身份，也没有与它连接过的记录。',
                              [peerId])
                          : '${tr('未加密连接')}\n$peerId',
                      style: const TextStyle(
                          fontSize: 13,
                          height: 1.5,
                          color: MdColors.textSecondary),
                    ),
                    if (encrypted) ...[
                      const SizedBox(height: 8),
                      Text(
                        tr('同一网络里的其他设备可能冒充它。确认这就是你要连接的电脑后再继续；继续之前不会发送密码。'),
                        style: const TextStyle(
                            fontSize: 13,
                            height: 1.5,
                            color: MdColors.textSecondary),
                      ),
                    ],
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
