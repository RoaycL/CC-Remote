// MyDesk desktop UI — design tokens.
// Light, airy layout: grey sidebar + white content, blue accent.
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show MyTheme;

/// MyDesk surfaces are always light. Wrapping them in this theme keeps the
/// app's dark theme (followed from the OS) from leaking into text selection,
/// popups and upstream widgets hosted inside MyDesk views.
ThemeData mdThemeData() {
  final base = MyTheme.lightTheme;
  return base.copyWith(
    colorScheme: base.colorScheme.copyWith(
      primary: MdColors.accent,
      surface: MdColors.contentBg,
      onSurface: MdColors.textPrimary,
    ),
    scaffoldBackgroundColor: MdColors.contentBg,
    dividerColor: MdColors.divider,
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: MdColors.accent,
      selectionColor: MdColors.accent.mdAlpha(0.22),
      selectionHandleColor: MdColors.accent,
    ),
  );
}

/// Applies [mdThemeData] to [child].
Widget mdThemed(Widget child) => Theme(data: mdThemeData(), child: child);

class MdColors {
  static const accent = Color(0xFF2F7CF6);
  static const accentLight = Color(0xFF5698FF);
  static const accentSoft = Color(0xFFE6F0FF);
  static const bannerStart = Color(0xFF2678F6);
  static const bannerEnd = Color(0xFF5397FF);
  static const sidebarBg = Color(0xFFF6F7F8);
  static const sidebarSelected = Color(0xFFE3E5E8);
  static const sidebarHover = Color(0xFFECEDEF);
  static const contentBg = Colors.white;
  static const cardBg = Color(0xFFFAFAFB);
  static const cardHover = Color(0xFFF2F3F5);
  static const cardBorder = Color(0xFFE9EBEE);
  static const divider = Color(0xFFEEEFF2);
  static const textPrimary = Color(0xFF1F2329);
  static const textSecondary = Color(0xFF646A73);
  static const textMuted = Color(0xFF7B818B);
  static const textTertiary = Color(0xFF9AA0A8);
  static const actionDisabled = Color(0xFFB8BCC4);
  static const online = Color(0xFF34C759);
  static const offline = Color(0xFFC9CDD4);
  static const offlineTile = Color(0xFFA9AEB7);
  static const pillDark = Color(0xFF1F2329);
  static const pillGrey = Color(0xFFE9EBEE);
}

class MdSizes {
  // Sizes below follow UU 4.50 (Windows Qt resources / skeleton CSS, macOS asset
  // catalog): sidebar 240 shrinking to 200, content 680, cards radius 8.
  static const sidebarWidth = 240.0;
  static const sidebarMinWidth = 200.0;
  // Windows: UU's title bar buttons are 48×48, so the bar is 48 high.
  static final topBarHeight = (defaultTargetPlatform == TargetPlatform.windows) ? 48.0 : 52.0;
  static const contentMaxWidth = 680.0;
  // 设备列表随窗口铺开（UU 同款），只在超宽窗口时封顶
  static const listMaxWidth = 1080.0;
  static const pagePadding = 40.0;
  static const radius = 8.0;
  static const itemHeight = 36.0;
}

class MdText {
  static const section = TextStyle(
      fontSize: 13, fontWeight: FontWeight.w500, color: MdColors.textPrimary);
  static const item = TextStyle(
      fontSize: 13.5, fontWeight: FontWeight.w500, color: MdColors.textPrimary);
  static const itemOffline = TextStyle(
      fontSize: 13.5, fontWeight: FontWeight.w400, color: MdColors.textMuted);
  static const itemDim =
      TextStyle(fontSize: 13.5, color: MdColors.textTertiary);
  static const title = TextStyle(
      fontSize: 15, fontWeight: FontWeight.w600, color: MdColors.textPrimary);
  static const h2 = TextStyle(
      fontSize: 16, fontWeight: FontWeight.w600, color: MdColors.textPrimary);
  static const body = TextStyle(fontSize: 13, color: MdColors.textPrimary);
  static const caption = TextStyle(fontSize: 12, color: MdColors.textSecondary);
  static const big = TextStyle(
      fontSize: 24,
      fontWeight: FontWeight.w700,
      color: MdColors.textPrimary,
      letterSpacing: 0.5);
}

BoxDecoration mdCard({Color? color, List<BoxShadow>? boxShadow}) =>
    BoxDecoration(
      color: color ?? MdColors.cardBg,
      borderRadius: BorderRadius.circular(MdSizes.radius),
      border: Border.all(color: MdColors.cardBorder),
      boxShadow: boxShadow,
    );

/// Opacity helper that compiles on Flutter 3.24 (Windows/Linux CI) and 3.44
/// (macOS): `Color.withValues` is 3.27+, `withOpacity` is deprecated there.
extension MdColorAlpha on Color {
  Color mdAlpha(double opacity) => withAlpha((opacity * 255).round());
}
