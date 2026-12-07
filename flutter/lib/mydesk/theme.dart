// MyDesk desktop UI — design tokens.
// Light, airy layout: grey sidebar + white content, blue accent.
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show MyTheme;

import 'windows_ui_font.dart';

ThemeData mdThemeData({bool dark = false}) {
  if (dark) return mdMacDarkTheme();
  final base = MyTheme.lightTheme;
  final font = mdWindowsUiFontFamily;
  final textTheme = _evenLeading(base.textTheme);
  final primaryTextTheme = _evenLeading(base.primaryTextTheme);
  return base.copyWith(
    textTheme: font == null ? textTheme : textTheme.apply(fontFamily: font),
    primaryTextTheme: font == null
        ? primaryTextTheme
        : primaryTextTheme.apply(fontFamily: font),
    colorScheme: base.colorScheme.copyWith(
      primary: MdColors.accent,
      surface: MdColors.contentBg,
      onSurface: MdColors.textPrimary,
    ),
    scaffoldBackgroundColor: MdColors.contentBg,
    dividerColor: MdColors.divider,
    // UU Windows QSS: white 12px tooltips with a black 35/255 border, 4px
    // scrollbars with a black 64/255 handle.
    tooltipTheme: defaultTargetPlatform == TargetPlatform.windows
        ? TooltipThemeData(
            // QSS 121: 12/400, line height 18, text black 0xE6.
            textStyle: const TextStyle(
                fontSize: 12,
                height: 1.5,
                fontWeight: FontWeight.w400,
                color: Color(0xE6000000)),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: const Color(0x23000000)),
              borderRadius: BorderRadius.circular(2),
            ),
          )
        : base.tooltipTheme,
    scrollbarTheme: defaultTargetPlatform == TargetPlatform.windows
        ? ScrollbarThemeData(
            // QSS 122–126: 4 wide, R1, min 8, 2 from the edge; darker while
            // hovered or dragged.
            thickness: const WidgetStatePropertyAll(4),
            radius: const Radius.circular(1),
            crossAxisMargin: 2,
            minThumbLength: 8,
            thumbColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.hovered) ||
                        states.contains(WidgetState.dragged)
                    ? const Color(0x73000000)
                    : const Color(0x40000000)),
          )
        : base.scrollbarTheme,
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: MdColors.accent,
      selectionColor: MdColors.accent.mdAlpha(0.22),
      selectionHandleColor: MdColors.accent,
    ),
  );
}

/// Material's text styles carry line heights (1.25–1.5) with proportional
/// leading, which pushes PingFang/Microsoft YaHei glyphs ~1 px below centre in
/// pills and buttons. UU centres them, so split the extra leading evenly.
TextTheme _evenLeading(TextTheme t) {
  TextStyle? e(TextStyle? s) =>
      s?.copyWith(leadingDistribution: TextLeadingDistribution.even);
  return t.copyWith(
    displayLarge: e(t.displayLarge),
    displayMedium: e(t.displayMedium),
    displaySmall: e(t.displaySmall),
    headlineLarge: e(t.headlineLarge),
    headlineMedium: e(t.headlineMedium),
    headlineSmall: e(t.headlineSmall),
    titleLarge: e(t.titleLarge),
    titleMedium: e(t.titleMedium),
    titleSmall: e(t.titleSmall),
    bodyLarge: e(t.bodyLarge),
    bodyMedium: e(t.bodyMedium),
    bodySmall: e(t.bodySmall),
    labelLarge: e(t.labelLarge),
    labelMedium: e(t.labelMedium),
    labelSmall: e(t.labelSmall),
  );
}

ThemeData mdMacDarkTheme() {
  final base = MyTheme.darkTheme;
  return base.copyWith(
    colorScheme: base.colorScheme.copyWith(
      primary: MdColors.accent,
      secondary: MdColors.darkAccentText,
      surface: MdColors.darkSurface,
      background: MdColors.darkSurface,
      onSurface: MdColors.darkText,
      error: MdColors.darkDanger,
    ),
    scaffoldBackgroundColor: MdColors.darkSurface,
    canvasColor: MdColors.darkSurface,
    cardColor: MdColors.darkRaised,
    dialogBackgroundColor: MdColors.darkRaised,
    dividerColor: MdColors.darkBorder,
    hoverColor: MdColors.darkBorder,
    inputDecorationTheme:
        base.inputDecorationTheme.copyWith(fillColor: MdColors.darkRaised),
    popupMenuTheme: base.popupMenuTheme.copyWith(color: MdColors.darkRaised),
    textTheme: _evenLeading(base.textTheme)
        .apply(bodyColor: MdColors.darkText, displayColor: MdColors.darkText),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: MdColors.darkAccentText,
      selectionColor: MdColors.accent.mdAlpha(0.22),
      selectionHandleColor: MdColors.darkAccentText,
    ),
  );
}

Widget mdThemed(Widget child) => Builder(
      builder: (context) => Theme(
        data: mdThemeData(dark: MdColors.isMacDark(context)),
        child: child,
      ),
    );

class MdColors {
  static const darkSurface = Color(0xFF242429); // color-bg-0
  static const darkRaised = Color(0xFF28282F); // color-bg-4
  static const darkControl = Color(0xFF454752); // color-custom-button1-normal
  static const darkControlHover =
      Color(0xFF515461); // color-custom-button1-hover
  static const darkText = Color(0xE0FFFFFF); // N100
  static const darkSecondary = Color(0xA8FFFFFF); // N200
  static const darkMuted = Color(0x70FFFFFF); // N300
  static const darkDisabled = Color(0x38FFFFFF); // N400
  static const darkOutline = Color(0x1FFFFFFF); // N500
  static const darkBorder = Color(0x14FFFFFF); // N600
  static const darkAccentText = Color(0xFF8CB8FF); // disableBrand
  static const darkDanger = Color(0xFFFA4B5A); // Functional_Red3
  static const focusBorder =
      Color(0xFF7DAAF0); // color-textfield-focus-border-color

  static bool isMacDark(BuildContext context) =>
      usesDarkPalette(Theme.of(context).brightness);

  static bool usesDarkPalette(Brightness brightness) =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.macOS &&
      brightness == Brightness.dark;

  static Color adaptive(BuildContext context, Color light, Color dark) =>
      isMacDark(context) ? dark : light;

  static Color primaryText(BuildContext context) =>
      adaptive(context, textPrimary, darkText);

  static Color secondaryText(BuildContext context) =>
      adaptive(context, textSecondary, darkSecondary);

  static Color mutedText(BuildContext context) =>
      adaptive(context, textMuted, darkMuted);

  // Palette from UU 4.50's macOS asset catalog (named colors); its Windows
  // stylesheets use the same brand blue (rgb 58,123,252).
  static const accent = Color(0xFF3A7BFC); // Brand_Brand1
  static const accentLight = Color(0xFF5B91FD); // DragDrop_ButtonTop
  static const accentSoft = Color(0xFFDEEAFF); // lightBrand
  static const accentHover = Color(0xFF275BD6); // darkBrand
  static const accentPressed = Color(0xFF1740B0); // clickBrand
  static const bannerStart = Color(0xFF2678F6);
  static const bannerEnd = Color(0xFF5397FF);
  static const sidebarBg = Color(0xFFF8F8F8); // BG_Sidebar
  static const sidebarSelected = Color(0xFFE4E4E4); // Black_8 on BG_Sidebar
  static const sidebarHover = Color(0xFFE9E9E9); // BG_Hover (Black_6)
  static const contentBg = Colors.white;
  static const cardBg = Color(0xFFFAFAFA); // Black_2
  static const cardHover = Color(0xFFF5F5F5); // Black_4
  static const cardBorder = Color(0xFFEBEBEB); // Black_8
  static const divider = Color(0xFFF0F0F0); // Black_6
  static const textPrimary = Color(0xFF262626); // Black_85
  static const textSecondary = Color(0xFF606266); // greyTitle
  static const textMuted = Color(0xFF8A8D91); // grey3
  static const textTertiary = Color(0xFF8A8D91); // grey3
  static const actionDisabled = Color(0xFFB0B3B8); // greyDisable
  static const online = Color(0xFF33DD36); // Functional_Online
  static const offline = Color(0xFFD0D2D6); // grey5
  static const offlineTile = Color(0xFFB0B3B8); // greyDisable
  static const pillDark = Color(0xFF262626);
  static const pillGrey = Color(0xFFE9ECF1); // greyDisable1
  static const danger = Color(0xFFE63E2A); // Functional_Red
  static const warning = Color(0xFFF57C2C); // Functional_Ready
}

/// UU 4.50 Windows main window, measured from a 100 % screenshot: one
/// blue-grey chrome for sidebar and title bar, near-white content.
class MdWin {
  static bool get on => defaultTargetPlatform == TargetPlatform.windows;
  static const chrome = Color(0xFFF0F5F8);
  static const chromeLine = Color(0xFFEBEEF0);
  static const content = Color(0xFFF8FBFD);
  static const selected = Color(0xFFE4E9EB);
  static const hover = Color(0xFFE9EEF1);
  static const cardBorder = Color(0xFFE4E4E4);
  static const toolSep = Color(0xFFDFE1E3);
  // QSS kBorderBlackAlpha24 / 15: input and card outlines.
  static const fieldBorder = Color(0x18000000);
  static const softBorder = Color(0x0F000000);
  // QSS kBorderGray117Alpha115: dialog shells such as the shortcut recorder.
  static const shellBorder = Color(0x73757575);
}

class MdSizes {
  // Sizes below follow UU 4.50 (Windows Qt resources / skeleton CSS, macOS asset
  // catalog): sidebar 240 shrinking to 200, content 680, cards radius 8.
  static const sidebarWidth = 240.0;
  static const sidebarMinWidth = 200.0;
  // Windows: UU's title bar buttons are 48×48, so the bar is 48 high.
  static final topBarHeight =
      (defaultTargetPlatform == TargetPlatform.windows) ? 48.0 : 52.0;
  static const contentMaxWidth = 680.0;
  // 设备列表随窗口铺开（UU 同款），只在超宽窗口时封顶
  static const listMaxWidth = 1080.0;
  static const pagePadding = 40.0;
  static const radius = 8.0;
  static const itemHeight = 36.0;
}

// UU 4.50 type scale: 14 for list text on both platforms, 16 semibold page
// titles; Windows body text is 14 px, macOS 13 pt.
class MdText {
  static const section = TextStyle(
      fontSize: 14, fontWeight: FontWeight.w500, color: MdColors.textPrimary);
  static const item = TextStyle(
      fontSize: 14, fontWeight: FontWeight.w500, color: MdColors.textPrimary);
  static const itemOffline = TextStyle(
      fontSize: 14, fontWeight: FontWeight.w400, color: MdColors.textMuted);
  static const itemDim = TextStyle(fontSize: 14, color: MdColors.textTertiary);
  static const title = TextStyle(
      fontSize: 16, fontWeight: FontWeight.w600, color: MdColors.textPrimary);
  static const h2 = TextStyle(
      fontSize: 16, fontWeight: FontWeight.w600, color: MdColors.textPrimary);
  static final body = TextStyle(
      fontSize: defaultTargetPlatform == TargetPlatform.windows ? 14 : 13,
      color: MdColors.textPrimary);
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
