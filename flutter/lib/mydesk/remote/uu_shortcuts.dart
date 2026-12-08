import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// UU Windows works out of the box with Ctrl+Alt+F (全屏) and Ctrl+Alt+→
/// (切换下一个屏幕). Until the user saves their own shortcut settings, the
/// stored config is empty and these are the bindings in force. Rust's matcher
/// uses the same JSON (src/keyboard/shortcuts.rs, reload_from_config).
const kMdDefaultShortcutsRaw =
    '{"enabled":true,"pass_through":false,"bindings":['
    '{"action":"toggle_fullscreen","mods":["primary","alt"],"key":"f"},'
    '{"action":"switch_display_next","mods":["primary","alt"],"key":"arrow_right"}]}';

String mdShortcutConfigRaw() {
  final raw = bind.mainGetLocalOption(key: kShortcutLocalConfigKey);
  if (raw.isEmpty && !kIsWeb && Platform.isWindows) {
    return kMdDefaultShortcutsRaw;
  }
  return raw;
}
