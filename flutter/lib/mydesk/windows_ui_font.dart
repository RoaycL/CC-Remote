import 'dart:io';

import 'package:flutter/material.dart';

// UU Remote's Windows UI font: the system's Microsoft YaHei UI.
const _family = 'Microsoft YaHei UI';
bool _loaded = false;

Future<void> mdLoadWindowsUiFont() async {
  _loaded = Platform.isWindows;
}

String? get mdWindowsUiFontFamily => _loaded ? _family : null;

ThemeData mdWindowsUiTheme(ThemeData theme) {
  if (!_loaded) return theme;
  final tooltip = theme.tooltipTheme.textStyle;
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _family),
    primaryTextTheme: theme.primaryTextTheme.apply(fontFamily: _family),
    tooltipTheme: tooltip == null
        ? theme.tooltipTheme
        : theme.tooltipTheme.copyWith(textStyle: mdWindowsUiWeight(tooltip)),
  );
}

// Microsoft YaHei UI has Regular and Bold only: Medium renders Regular and
// SemiBold or heavier renders Bold, like UU and the WinUI side
// (md_winui_internal.h).
TextStyle mdWindowsUiWeight(TextStyle style) {
  if (!_loaded) return style;
  final weight = style.fontWeight ?? FontWeight.normal;
  return style.copyWith(
    fontFamily: _family,
    fontWeight: weight.value <= FontWeight.w500.value
        ? FontWeight.w400
        : FontWeight.w700,
  );
}
