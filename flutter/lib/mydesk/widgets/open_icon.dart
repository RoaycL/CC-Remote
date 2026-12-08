import 'dart:convert' show utf8;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_svg/flutter_svg.dart';

/// MyDesk's licensed outline icons. Unmapped actions keep their existing glyph.
class MdOpenIcon extends StatelessWidget {
  const MdOpenIcon(this.icon,
      {super.key, this.size, this.color, this.strokeWidth});

  final IconData icon;
  final double? size;
  final Color? color;

  /// Stroke width in the 24-unit viewBox (the assets use 2); null keeps it.
  final double? strokeWidth;

  // IconData has value equality, so Dart rejects it as a const map key.
  static final _assets = Map<IconData, String>.unmodifiable({
    Icons.devices_other_outlined: 'tabler-devices-pc',
    Icons.grid_view_rounded: 'lucide-layout-grid',
    Icons.grid_view_outlined: 'lucide-layout-grid',
    Icons.handshake_outlined: 'tabler-device-remote',
    Icons.connect_without_contact: 'lucide-screen-share',
    Icons.screen_share_outlined: 'lucide-screen-share',
    Icons.bookmark_rounded: 'lucide-bookmark',
    Icons.settings_outlined: 'lucide-settings',
    Icons.keyboard_arrow_up_rounded: 'lucide-chevron-up',
    Icons.keyboard_arrow_down_rounded: 'lucide-chevron-down',
    Icons.chevron_right_rounded: 'lucide-chevron-right',
    Icons.chevron_left_rounded: 'lucide-chevron-left',
    Icons.expand_more_rounded: 'lucide-chevron-down',
    Icons.expand_less_rounded: 'lucide-chevron-up',
    Icons.apple: 'lucide-laptop',
    Icons.phone_iphone: 'lucide-smartphone',
    Icons.android: 'lucide-smartphone',
    Icons.terminal: 'lucide-square-terminal',
    Icons.window: 'lucide-monitor',
    Icons.arrow_forward_rounded: 'lucide-arrow-right',
    Icons.wifi_rounded: 'lucide-wifi',
    Icons.drive_folder_upload_outlined: 'lucide-folder-sync',
    Icons.ondemand_video_outlined: 'lucide-square-play',
    Icons.terminal_outlined: 'lucide-square-terminal',
    Icons.swap_horiz_rounded: 'tabler-plug-connected',
    Icons.restart_alt_rounded: 'lucide-rotate-ccw',
    Icons.power_settings_new_rounded: 'lucide-power',
    Icons.more_vert_rounded: 'lucide-ellipsis-vertical',
    Icons.refresh_rounded: 'lucide-refresh-cw',
    Icons.account_circle_outlined: 'lucide-user-round',
    Icons.menu_rounded: 'lucide-menu',
    Icons.dns_outlined: 'lucide-server',
    Icons.lock_outline_rounded: 'lucide-lock-keyhole',
    Icons.system_update_alt_rounded: 'lucide-circle-arrow-up',
    Icons.info_outline_rounded: 'lucide-info',
    Icons.tune_rounded: 'lucide-sliders-horizontal',
    Icons.monitor_outlined: 'lucide-monitor',
    Icons.add: 'lucide-plus',
    Icons.verified_user_outlined: 'lucide-shield-check',
    Icons.gpp_maybe_outlined: 'tabler-shield-bolt',
    Icons.fullscreen: 'lucide-maximize',
    Icons.fullscreen_exit: 'lucide-minimize',
    Icons.logout: 'lucide-log-out',
    Icons.skip_next: 'lucide-arrow-right-left',
    Icons.image_outlined: 'lucide-image',
    Icons.crop_square: 'lucide-app-window',
    Icons.volume_up_outlined: 'lucide-volume-2',
    Icons.shield_outlined: 'tabler-shield-bolt',
    Icons.keyboard_outlined: 'lucide-usb',
    Icons.build_outlined: 'lucide-box',
    Icons.more_horiz: 'lucide-layout-grid',
    Icons.zoom_in: 'lucide-zoom-in',
    Icons.tune: 'lucide-sliders-horizontal',
    Icons.lock_open_rounded: 'lucide-lock-open',
    Icons.password_rounded: 'lucide-key-round',
    Icons.visibility_off_outlined: 'lucide-eye-off',
  });

  static String? assetNameFor(IconData? icon) => _assets[icon];

  @override
  Widget build(BuildContext context) {
    final asset = assetNameFor(icon);
    if (asset == null) return Icon(icon, size: size, color: color);
    final theme = IconTheme.of(context);
    final dimension = size ?? theme.size ?? 24.0;
    final foreground = color ?? theme.color ?? Colors.black;
    final opacity = theme.opacity ?? 1.0;
    final path = 'assets/mydesk_icons/$asset.svg';
    final stroke = strokeWidth;
    return SvgPicture(
      stroke == null ? SvgAssetLoader(path) : _StrokeSvgLoader(path, stroke),
      width: dimension,
      height: dimension,
      colorFilter: ColorFilter.mode(
        foreground.withAlpha((foreground.alpha * opacity).round()),
        BlendMode.srcIn,
      ),
      excludeFromSemantics: true,
    );
  }
}

/// Loads an outline asset with its stroke-width replaced (cached per width).
@immutable
class _StrokeSvgLoader extends SvgLoader<ByteData> {
  const _StrokeSvgLoader(this.assetName, this.strokeWidth);

  final String assetName;
  final double strokeWidth;

  @override
  Future<ByteData?> prepareMessage(BuildContext? context) =>
      rootBundle.load(assetName);

  @override
  String provideSvg(ByteData? message) => utf8
      .decode(Uint8List.sublistView(message!), allowMalformed: true)
      .replaceAll('stroke-width="2"', 'stroke-width="$strokeWidth"');

  @override
  int get hashCode => Object.hash(assetName, strokeWidth);

  @override
  bool operator ==(Object other) =>
      other is _StrokeSvgLoader &&
      other.assetName == assetName &&
      other.strokeWidth == strokeWidth;
}
