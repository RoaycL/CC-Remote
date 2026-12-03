// MyDesk desktop UI — design tokens.
// Light, airy layout: grey sidebar + white content, blue accent.
import 'package:flutter/material.dart';

class MdColors {
  static const accent = Color(0xFF4D86F0);
  static const accentLight = Color(0xFF6A9BF5);
  static const sidebarBg = Color(0xFFF6F7F9);
  static const sidebarSelected = Color(0xFFE5E7EB);
  static const sidebarHover = Color(0xFFEDEEF1);
  static const contentBg = Colors.white;
  static const cardBg = Color(0xFFF9FAFB);
  static const cardBorder = Color(0xFFE8EAED);
  static const divider = Color(0xFFEEEFF2);
  static const textPrimary = Color(0xFF1F2329);
  static const textSecondary = Color(0xFF646A73);
  static const textTertiary = Color(0xFF9AA0A8);
  static const online = Color(0xFF34C759);
  static const offline = Color(0xFFC9CDD4);
  static const pillDark = Color(0xFF1F2329);
  static const pillGrey = Color(0xFFE5E7EB);
}

class MdSizes {
  static const sidebarWidth = 240.0;
  static const topBarHeight = 52.0;
  static const contentMaxWidth = 600.0;
  static const radius = 8.0;
  static const itemHeight = 36.0;
}

class MdText {
  static const section = TextStyle(
      fontSize: 13, fontWeight: FontWeight.w500, color: MdColors.textPrimary);
  static const item = TextStyle(fontSize: 14, color: MdColors.textPrimary);
  static const itemDim = TextStyle(fontSize: 14, color: MdColors.textTertiary);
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

BoxDecoration mdCard({Color? color}) => BoxDecoration(
      color: color ?? MdColors.cardBg,
      borderRadius: BorderRadius.circular(MdSizes.radius),
      border: Border.all(color: MdColors.cardBorder),
    );
