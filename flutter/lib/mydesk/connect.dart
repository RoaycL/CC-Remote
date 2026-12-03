import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

Future<void> mdConnect(BuildContext context, String id,
    {bool viewOnly = false,
    bool isFileTransfer = false,
    bool isTerminal = false,
    bool isTcpTunneling = false}) async {
  id = id.replaceAll(' ', '');
  if (id.isEmpty) return;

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
      isTcpTunneling: isTcpTunneling);
}
