import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'devices.dart';
import 'i18n/i18n.dart';

/// Peer option holding the last display name seen in the device list.
const mdNameHintKey = 'md-name-hint';

Future<void> mdConnect(BuildContext context, String id,
    {bool viewOnly = false,
    bool isFileTransfer = false,
    bool isTerminal = false,
    bool isTcpTunneling = false,
    String? password}) async {
  id = id.replaceAll(' ', '');
  if (id.isEmpty) return;
  // 不能远程控制本机（侧栏、设备页、手动输入都会走到这里）
  final rawId = id.split('@').first;
  final selfId = MdDevices.instance.selfId;
  final myId = selfId.isNotEmpty ? selfId : await bind.mainGetMyId();
  if (myId.isNotEmpty && rawId == myId) {
    showToast(tr('这是本机，不能远程控制自己'));
    return;
  }

  // The session window runs in its own engine without the device list; leave it the
  // name this window shows so the tab reads 「Mac mini」 rather than an ID while connecting.
  final known = MdDevices.instance.byId(rawId);
  if (known != null) {
    final name = mdDisplayName(known);
    if (name != known.id) {
      bind.mainSetPeerOptionSync(id: rawId, key: mdNameHintKey, value: name);
    }
  }

  if (!isFileTransfer && !isTerminal && !isTcpTunneling) {
    // Use the PeerConfig ID that the native login handler will load.
    final relayId = await bind.mainHandleRelayId(id: id);
    final parts = relayId.split('@');
    var peerId = relayId;
    if (parts.length > 1) {
      final rawId = await bind.mainHandleRelayId(id: parts.first);
      final server = parts[1].split('?').first;
      peerId = '$rawId@$server';
    }
    if (peerId.isEmpty || !context.mounted) return;
    bind.mainSetPeerOptionSync(
        id: peerId, key: kOptionViewOnly, value: viewOnly ? 'Y' : '');
  }

  await connect(context, id,
      isFileTransfer: isFileTransfer,
      isTerminal: isTerminal,
      isTcpTunneling: isTcpTunneling,
      password: password);
}
