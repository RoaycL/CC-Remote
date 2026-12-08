import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

const _family = 'MiSans VF';
bool _loaded = false;

Future<void> mdLoadWindowsUiFont() async {
  final font = File(path.join(path.dirname(Platform.resolvedExecutable), 'data',
      'fonts', 'MiSansVF.ttf'));
  try {
    final bytes = await font.readAsBytes();
    await (FontLoader(_family)
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
    _loaded = true;
  } catch (error) {
    debugPrint('Windows UI font could not be loaded: $error');
  }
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

// Flutter 3.24 selects a face with FontWeight, but needs the variable axis set
// explicitly to render different weights from the single bundled face.
// UU Windows uses Microsoft YaHei UI (Regular/Bold only) and MiSans reads
// heavier at the same weight, so like the WinUI side (md_winui_internal.h)
// Medium renders Regular and heavier weights one step lighter.
TextStyle mdWindowsUiWeight(TextStyle style) {
  if (!_loaded) return style;
  final weight =
      (FontWeight.values.indexOf(style.fontWeight ?? FontWeight.normal) + 1) *
          100;
  final rendered = weight <= 500 ? 400 : weight - 100;
  return style.copyWith(
    fontFamily: _family,
    fontVariations: [FontVariation.weight(rendered.toDouble())],
  );
}
