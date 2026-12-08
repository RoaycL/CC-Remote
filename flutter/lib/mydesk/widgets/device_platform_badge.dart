import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../devices.dart';
import '../native/md_shell.dart' show mdPlatformSymbol;
import '../theme.dart';

/// Sidebars and device lists use the same platform artwork and online colours.
class MdDevicePlatformBadge extends StatelessWidget {
  const MdDevicePlatformBadge({
    super.key,
    required this.peer,
    this.inList = false,
    this.local = false,
    this.showStatus = true,
  });

  final Peer peer;
  final bool inList;
  final bool local;

  /// False where UU shows no online state (全部设备): always the accent tile.
  final bool showStatus;

  @override
  Widget build(BuildContext context) {
    final size = inList ? 22.0 : 18.0;
    final glyphSize = inList ? 14.0 : 12.0;
    final asset = switch (mdPlatformSymbol(peer)) {
      'apple.logo' => 'cc-platform-apple',
      'square.grid.2x2.fill' => 'cc-platform-windows',
      _ => null,
    };
    return SizedBox.square(
      dimension: inList ? size : 20,
      child: Center(
        child: Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color:
                !showStatus || peer.online || local ? MdColors.accent : MdColors.offlineTile,
            borderRadius: BorderRadius.circular(inList ? 5 : 4),
          ),
          child: asset == null
              ? Icon(mdPlatformIcon(peer), size: glyphSize, color: Colors.white)
              : SvgPicture.asset(
                  'assets/mydesk_icons/$asset.svg',
                  width: glyphSize,
                  height: glyphSize,
                  colorFilter: const ColorFilter.mode(
                    Colors.white,
                    BlendMode.srcIn,
                  ),
                  excludeFromSemantics: true,
                ),
        ),
      ),
    );
  }
}
