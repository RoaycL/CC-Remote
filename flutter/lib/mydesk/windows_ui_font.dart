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
TextStyle mdWindowsUiWeight(TextStyle style) {
  if (!_loaded) return style;
  final weight = style.fontWeight ?? FontWeight.normal;
  return style.copyWith(
    fontFamily: _family,
    fontVariations: [
      FontVariation.weight((FontWeight.values.indexOf(weight) + 1) * 100.0)
    ],
  );
}
